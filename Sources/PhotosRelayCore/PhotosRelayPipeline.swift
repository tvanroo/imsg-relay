import Foundation
import RelayCore

public enum PhotosBackfillStart: Sendable {
  case automatic
  case userInitiated
}

public enum PhotosBackfillError: LocalizedError, Equatable {
  case recoveryRequired

  public var errorDescription: String? {
    "Several interruptions stopped the backup. Resume to check the archive and skip verified copies."
  }
}

public struct PilotRunReport: Codable, Sendable, Equatable {
  public let scannedAssets: Int
  public let revisionsCreated: Int
  public let skippedIdentical: Int
  public let excludedAssets: Int
  public let pendingAssets: Int
  public let conflictAssets: Int
  public let secondaryDeliveriesSucceeded: Int
  public let secondaryDeliveriesFailed: Int
  public let retainedDeletedAssets: Int

  public init(
    scannedAssets: Int = 0,
    revisionsCreated: Int = 0,
    skippedIdentical: Int = 0,
    excludedAssets: Int = 0,
    pendingAssets: Int = 0,
    conflictAssets: Int = 0,
    secondaryDeliveriesSucceeded: Int = 0,
    secondaryDeliveriesFailed: Int = 0,
    retainedDeletedAssets: Int = 0
  ) {
    self.scannedAssets = scannedAssets
    self.revisionsCreated = revisionsCreated
    self.skippedIdentical = skippedIdentical
    self.excludedAssets = excludedAssets
    self.pendingAssets = pendingAssets
    self.conflictAssets = conflictAssets
    self.secondaryDeliveriesSucceeded = secondaryDeliveriesSucceeded
    self.secondaryDeliveriesFailed = secondaryDeliveriesFailed
    self.retainedDeletedAssets = retainedDeletedAssets
  }
}

public struct ReconciliationReport: Codable, Sendable, Equatable {
  public let runID: String
  public let generatedAt: Date
  public let counts: PhotosInventoryCounts
  public let oldestPendingItem: PendingAssetSummary?
  public let missingComponents: [MissingComponentReport]
  public let lastVerifiedDeliveryAt: Date?
  public let lastOffNASBackup: OffNASBackupStatus
  public let reportFilePath: String?
}

public struct PhotosProgressUpdate: Sendable, Equatable {
  public let phase: String
  public let state: PipelineState
  public let processedInRun: Int
  public let verifiedCount: Int
  public let pendingCount: Int
  public let totalBaseline: Int
  public let bytesTransferredInRun: Int64
  public let itemsPerMinute: Double?
  public let bytesPerSecond: Double?
  public let estimatedSecondsRemaining: TimeInterval?
  public let currentAssetFilename: String?

  public init(
    phase: String,
    state: PipelineState,
    processedInRun: Int = 0,
    verifiedCount: Int = 0,
    pendingCount: Int = 0,
    totalBaseline: Int = 0,
    bytesTransferredInRun: Int64 = 0,
    itemsPerMinute: Double? = nil,
    bytesPerSecond: Double? = nil,
    estimatedSecondsRemaining: TimeInterval? = nil,
    currentAssetFilename: String? = nil
  ) {
    self.phase = phase
    self.state = state
    self.processedInRun = processedInRun
    self.verifiedCount = verifiedCount
    self.pendingCount = pendingCount
    self.totalBaseline = totalBaseline
    self.bytesTransferredInRun = bytesTransferredInRun
    self.itemsPerMinute = itemsPerMinute
    self.bytesPerSecond = bytesPerSecond
    self.estimatedSecondsRemaining = estimatedSecondsRemaining
    self.currentAssetFilename = currentAssetFilename
  }
}

public actor PhotosRelayPipeline: ManagedPipeline {
  public nonisolated let id: String
  public nonisolated let kind: PipelineKind = .photosArchive
  public nonisolated let displayName = "Apple Photos -> Archive"

  let library: any PhotosLibraryProviding
  let inventoryStore: PhotosInventoryStore
  let journal: PublicationJournal
  let stagingManager: StagingManager
  let primaryDestination: any ArchiveDestination
  private(set) var secondaryDestinations: [any ArchiveDestination]
  private let offNASMonitor = OffNASBackupMonitor()
  let faultInjector: FaultInjector?
  private let onEvent: (@Sendable (PipelineEvent) -> Void)?
  private let onProgress: (@Sendable (PhotosProgressUpdate) -> Void)?
  let rateLimiter = RelayRateLimiter()
  let cloudGovernor: PhotosCloudDownloadGovernor

  private(set) var config: PhotosPipelineConfig
  private(set) var throttleConfig: RelayThrottleConfig
  private var offNASMarkerRootURL: URL?
  var state: PipelineState = .idle
  var lastActivityAt: Date?
  var lastError: String?
  var trackingBackfill = false
  private(set) var isRunning = false
  private(set) var isPaused = false
  var wasCloudDiskThrottled = false
  var activeLiveCount = 0
  var unavailableStorage: Set<String> = []

  /// Only retry a transport interruption. The expected volume must pass the identity check. Bad credentials,
  /// conflicts and unsupported files need a user decision or different input.
  func noteUnavailableStorage(_ error: Error, id: String) {
    switch error {
    case DestinationError.offline, DestinationError.disconnectedMidCopy,
      DestinationError.unmountedStub,
      DestinationError.wrongVolumeUUID:
      unavailableStorage.insert(id)
    case let error as URLError
    where [
      .notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost,
      .cannotConnectToHost,
    ].contains(error.code):
      unavailableStorage.insert(id)
    default: break
    }
  }

  public func takeUnavailableStorage() -> Set<String> {
    defer { unavailableStorage.removeAll() }
    return unavailableStorage
  }

  private(set) var retryDelaySeconds: TimeInterval = 0.2
  var activeOperation: String?
  private var liveProcessedCount: Int?
  var liveTotalCount: Int?
  var liveItemsPerMinute: Double?
  var liveBytesPerSecond: Double?
  var liveETA: TimeInterval?

  public init(
    id: String = "photos_archive",
    library: any PhotosLibraryProviding,
    inventoryStore: PhotosInventoryStore,
    journal: PublicationJournal,
    stagingManager: StagingManager,
    primaryDestination: any ArchiveDestination,
    secondaryDestinations: [any ArchiveDestination] = [],
    config: PhotosPipelineConfig,
    throttleConfig: RelayThrottleConfig = RelayThrottleConfig(),
    offNASMarkerRootURL: URL? = nil,
    faultInjector: FaultInjector? = nil,
    retryDelaySeconds: TimeInterval = 0.2,
    cloudGovernor: PhotosCloudDownloadGovernor = PhotosCloudDownloadGovernor(),
    onEvent: (@Sendable (PipelineEvent) -> Void)? = nil,
    onProgress: (@Sendable (PhotosProgressUpdate) -> Void)? = nil
  ) {
    self.id = id
    self.library = library
    self.inventoryStore = inventoryStore
    self.journal = journal
    self.stagingManager = stagingManager
    self.primaryDestination = primaryDestination
    self.secondaryDestinations = secondaryDestinations
    self.config = config
    self.throttleConfig = throttleConfig
    self.offNASMarkerRootURL = offNASMarkerRootURL
    self.faultInjector = faultInjector
    self.retryDelaySeconds = retryDelaySeconds
    self.cloudGovernor = cloudGovernor
    self.onEvent = onEvent
    self.onProgress = onProgress
  }

  public func updateConfig(_ newConfig: PhotosPipelineConfig) {
    self.config = newConfig
  }

  public func updateThrottleConfig(_ newConfig: RelayThrottleConfig) {
    self.throttleConfig = newConfig
  }

  public func setUserPaused(_ paused: Bool) {
    self.isPaused = paused
    if paused {
      state = .paused
      activeOperation = "Paused by user"
    } else if state == .paused {
      state = isRunning ? .running : .idle
      activeOperation = nil
    }
    emitProgress(
      phase: paused ? "Paused by user" : "Resuming...",
      processedInRun: liveProcessedCount ?? 0,
      bytesTransferredInRun: 0
    )
  }

  public func updateSecondaryDestinations(_ destinations: [any ArchiveDestination]) {
    self.secondaryDestinations = destinations
  }

  func ensurePhotosAuthorized() async -> PhotosAuthorizationState {
    var auth = await library.authorizationStatus()
    if auth == .notDetermined {
      auth = await library.requestAuthorizationIfNeeded()
    }
    return auth
  }

  func permissionErrorMessage(for auth: PhotosAuthorizationState) -> String {
    if auth == .notDetermined {
      return
        "Apple Photos permission has not been granted yet. Approve the system prompt "
        + "or enable Mac Relay in System Settings -> Privacy & Security -> Photos."
    }
    return
      "Apple Photos permission \(auth.rawValue). Enable Mac Relay in System Settings -> Privacy & Security -> Photos."
  }

  public func start() async {
    guard !isRunning else { return }
    isRunning = true
    isPaused = false
    lastError = nil

    let auth = await ensurePhotosAuthorized()
    guard auth.canReadAssets else {
      state = .permissionDenied
      let msg = permissionErrorMessage(for: auth)
      lastError = msg
      emit(.warning, msg)
      return
    }

    do {
      _ = try await primaryDestination.ensureArchiveIdentity()
      try await recoverPendingIntents()
      state = .running
      lastActivityAt = Date()
      emit(.info, "Photos archive pipeline active -> \(primaryDestination.name)")
    } catch let err as StagingError {
      applyStagingError(err)
    } catch let err as DestinationError {
      applyDestinationError(err)
    } catch {
      state = .error
      lastError = error.localizedDescription
      emit(.error, "Photos pipeline startup failed: \(error.localizedDescription)")
    }
  }

  public func stop() async {
    isRunning = false
    if trackingBackfill { try? inventoryStore.markBackfillInterruptedCleanly() }
    state = .idle
    emit(.info, "Photos archive pipeline stopped cleanly")
  }

  public func handleSystemSleep() async {
    if trackingBackfill { try? inventoryStore.markBackfillInterruptedCleanly() }
  }

  public func handleSystemWake() async {
    guard isRunning else { return }
    _ = try? await primaryDestination.checkHealth()
    try? await recoverPendingIntents()
    if state == .pausedDiskFull || state == .destinationOffline {
      _ = try? await recoverAfterPause()
    }
  }

  public func healthSnapshot() async -> PipelineHealthSnapshot {
    let counts = try? inventoryStore.countsSummary()
    var metrics: [String: String] = [:]
    if let counts {
      metrics["totalBaseline"] = "\(counts.totalBaseline)"
      metrics["verified"] = "\(counts.verifiedCount)"
      metrics["pending"] = "\(counts.pendingCount + counts.discoveredCount)"
      metrics["excluded"] = "\(counts.excludedCount)"
      metrics["conflict"] = "\(counts.conflictCount)"
      metrics["sourceDeletedRetained"] = "\(counts.sourceDeletedRetainedCount)"
    }
    return PipelineHealthSnapshot(
      id: id,
      kind: kind,
      displayName: displayName,
      state: state,
      lastActivityAt: lastActivityAt,
      lastVerifiedDeliveryAt: counts?.lastVerifiedDeliveryAt,
      pendingCount: (counts?.pendingCount ?? 0) + (counts?.discoveredCount ?? 0),
      errorMessage: lastError,
      metrics: metrics,
      activeOperation: activeOperation,
      processedCount: liveProcessedCount ?? counts?.verifiedCount,
      totalCount: liveTotalCount ?? counts?.totalBaseline,
      itemsPerMinute: liveItemsPerMinute,
      bytesPerSecond: liveBytesPerSecond,
      estimatedSecondsRemaining: liveETA,
      destinationSummary: primaryDestination.name
    )
  }
}

extension PhotosRelayPipeline {
  private func recoverAfterPause() async throws -> Bool {
    _ = try await stagingManager.checkAvailableSpace()
    _ = try await primaryDestination.checkHealth()
    state = .running
    lastError = nil
    return true
  }

  func applyStagingError(_ err: StagingError) {
    state = .pausedDiskFull
    lastError = err.localizedDescription
    emit(.error, err.localizedDescription)
  }

  func applyDestinationError(_ err: DestinationError) {
    noteUnavailableStorage(err, id: primaryDestination.id)
    switch err {
    case .httpError(let code, _) where code == 401 || code == 403:
      state = .error
      activeOperation = "Authentication failed (HTTP \(code))"
    case .invalidConfiguration:
      state = .error
      activeOperation = "Destination configuration error"
    default:
      state = .destinationOffline
      activeOperation = "Destination offline"
    }
    lastError = err.localizedDescription
    emit(.error, err.localizedDescription)
  }

  func emit(_ level: PipelineEvent.Level, _ summary: String) {
    lastActivityAt = Date()
    onEvent?(PipelineEvent(pipelineID: id, level: level, summary: summary))
  }

  func emitProgress(
    phase: String,
    processedInRun: Int,
    bytesTransferredInRun: Int64,
    itemsPerMinute: Double? = nil,
    bytesPerSecond: Double? = nil,
    estimatedSecondsRemaining: TimeInterval? = nil,
    currentAssetFilename: String? = nil
  ) {
    liveProcessedCount = processedInRun
    let counts = try? inventoryStore.countsSummary()
    let verified = counts?.verifiedCount ?? 0
    let pending = (counts?.pendingCount ?? 0) + (counts?.discoveredCount ?? 0)
    let total = counts?.totalBaseline ?? (liveTotalCount ?? 0)
    liveTotalCount = total
    onProgress?(
      PhotosProgressUpdate(
        phase: phase,
        state: state,
        processedInRun: processedInRun,
        verifiedCount: verified,
        pendingCount: pending,
        totalBaseline: total,
        bytesTransferredInRun: bytesTransferredInRun,
        itemsPerMinute: itemsPerMinute,
        bytesPerSecond: bytesPerSecIfAvailable(bytesPerSecond),
        estimatedSecondsRemaining: estimatedSecondsRemaining,
        currentAssetFilename: currentAssetFilename
      )
    )
  }

  private func bytesPerSecIfAvailable(_ raw: Double?) -> Double? {
    guard let raw, raw > 0 else { return nil }
    return raw
  }
}

extension PhotosRelayPipeline {
  public func generateReconciliationReport(
    writeReportFile: Bool = true,
    now: Date = Date()
  ) throws -> ReconciliationReport {
    let counts = try inventoryStore.countsSummary()
    let oldest = try inventoryStore.oldestPendingItem()
    let missing = try inventoryStore.missingComponentsBreakdown()

    let markerRoot: URL?
    if let explicit = offNASMarkerRootURL {
      markerRoot = explicit
    } else if let fsDest = primaryDestination as? AtomicFilesystemDestination {
      markerRoot = fsDest.currentArchiveRootURL()
    } else {
      markerRoot = nil
    }

    let offNAS: OffNASBackupStatus
    if let markerRoot {
      offNAS = offNASMonitor.evaluate(
        archiveRootURL: markerRoot,
        maxStaleHours: config.offNASMaxStaleHours,
        now: now
      )
    } else {
      offNAS = OffNASBackupStatus(
        state: .missing, detail: "No filesystem root configured for marker check.")
    }

    let runID = UUID().uuidString.lowercased()
    var savedPath: String?
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601

    var report = ReconciliationReport(
      runID: runID,
      generatedAt: now,
      counts: counts,
      oldestPendingItem: oldest,
      missingComponents: missing,
      lastVerifiedDeliveryAt: counts.lastVerifiedDeliveryAt,
      lastOffNASBackup: offNAS,
      reportFilePath: nil
    )

    if writeReportFile, let fsDest = primaryDestination as? AtomicFilesystemDestination {
      let reportsDir = fsDest.currentArchiveRootURL().appendingPathComponent(
        "_reports", isDirectory: true)
      if (try? FileManager.default.createDirectory(
        at: reportsDir, withIntermediateDirectories: true)) != nil
      {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(secondsFromGMT: 0)
        df.dateFormat = "yyyy-MM-dd'T'HH-mm-ss'Z'"
        let fileURL = reportsDir.appendingPathComponent(
          "reconciliation-\(df.string(from: now)).json")
        report = ReconciliationReport(
          runID: runID,
          generatedAt: now,
          counts: counts,
          oldestPendingItem: oldest,
          missingComponents: missing,
          lastVerifiedDeliveryAt: counts.lastVerifiedDeliveryAt,
          lastOffNASBackup: offNAS,
          reportFilePath: fileURL.path
        )
        let data = try encoder.encode(report)
        try? data.write(to: fileURL, options: .atomic)
        savedPath = fileURL.path
      }
    }

    let finalData = try encoder.encode(report)
    let jsonStr = String(data: finalData, encoding: .utf8) ?? "{}"
    try inventoryStore.recordReconciliationRun(
      runID: runID, ranAt: now, counts: counts, reportJSON: jsonStr)

    if savedPath != nil {
      return report
    }
    return report
  }
}
