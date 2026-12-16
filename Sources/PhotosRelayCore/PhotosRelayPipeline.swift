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

  private let library: any PhotosLibraryProviding
  private let inventoryStore: PhotosInventoryStore
  private let journal: PublicationJournal
  private let stagingManager: StagingManager
  private let primaryDestination: any ArchiveDestination
  private var secondaryDestinations: [any ArchiveDestination]
  private let offNASMonitor = OffNASBackupMonitor()
  private let faultInjector: FaultInjector?
  private let onEvent: (@Sendable (PipelineEvent) -> Void)?
  private let onProgress: (@Sendable (PhotosProgressUpdate) -> Void)?
  private let rateLimiter = RelayRateLimiter()
  private let cloudGovernor: PhotosCloudDownloadGovernor

  private var config: PhotosPipelineConfig
  private var throttleConfig: RelayThrottleConfig
  private var offNASMarkerRootURL: URL?
  private var state: PipelineState = .idle
  private var lastActivityAt: Date?
  private var lastError: String?
  private var trackingBackfill = false
  private var isRunning = false
  private var isPaused = false
  private var wasCloudDiskThrottled = false
  private var activeLiveCount = 0
  private var retryDelaySeconds: TimeInterval = 0.2
  private var activeOperation: String?
  private var liveProcessedCount: Int?
  private var liveTotalCount: Int?
  private var liveItemsPerMinute: Double?
  private var liveBytesPerSecond: Double?
  private var liveETA: TimeInterval?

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

  private func ensurePhotosAuthorized() async -> PhotosAuthorizationState {
    var auth = await library.authorizationStatus()
    if auth == .notDetermined {
      auth = await library.requestAuthorizationIfNeeded()
    }
    return auth
  }

  private func permissionErrorMessage(for auth: PhotosAuthorizationState) -> String {
    if auth == .notDetermined {
      return
        "Apple Photos permission has not been granted yet. Approve the system prompt or enable Mac Relay in System Settings -> Privacy & Security -> Photos."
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

  // MARK: - Startup Journal & Staging Recovery (Pass 2 Critical)

  /// Inspects incomplete intents in `PublicationJournal`.
  /// - If destination already holds a verified `rev-NNNN` matching the intent fingerprint
  ///   (crash right after publish, before SQLite commit), adopts it into `PhotosInventoryStore`
  ///   with zero duplicate revisions.
  /// - Otherwise cleans up orphaned `.tmp.<intentID>` and local staging dirs and marks intent abandoned.
  public func recoverPendingIntents() async throws {
    let incomplete = try journal.incompleteIntents(pipelineID: id)
    for intent in incomplete where intent.destinationID == primaryDestination.id {
      if let verifiedResult = try? await primaryDestination.verifyRevision(
        relativeAssetDir: intent.relativeAssetDir,
        revisionName: intent.revisionName
      ),
        verifiedResult.verified,
        verifiedResult.revisionFingerprint == intent.fingerprint
      {
        // Post-publish crash recovery: read manifest from destination and commit locally
        let revDirManifest = try? loadDestinationManifest(
          relativeAssetDir: intent.relativeAssetDir,
          revisionName: intent.revisionName
        )
        if let manifest = revDirManifest {
          try inventoryStore.recordVerifiedRevision(
            assetID: intent.assetID,
            relativeAssetDir: intent.relativeAssetDir,
            manifest: manifest,
            destinationID: primaryDestination.id
          )
        }
        try journal.updateState(intentID: intent.intentID, state: .verified)
        stagingManager.cleanupDirectory(intentID: intent.intentID)
        emit(
          .info,
          "Recovered post-publish intent for \(intent.assetID) (\(intent.revisionName)) without duplicating"
        )
      } else {
        await primaryDestination.cleanupTemp(
          relativeAssetDir: intent.relativeAssetDir,
          intentID: intent.intentID
        )
        stagingManager.cleanupDirectory(intentID: intent.intentID)
        try journal.updateState(
          intentID: intent.intentID,
          state: .abandoned,
          errorMessage: "Recovered incomplete pre-publish intent on startup"
        )
        emit(.info, "Cleaned incomplete pre-publish intent \(intent.intentID) for retry")
      }
    }
    _ = stagingManager.cleanupOrphans()
  }

  private func loadDestinationManifest(relativeAssetDir: String, revisionName: String) throws
    -> ArchiveManifest?
  {
    guard let fsDest = primaryDestination as? AtomicFilesystemDestination else {
      return nil
    }
    let manifestURL = fsDest.rootURL
      .appendingPathComponent(relativeAssetDir, isDirectory: true)
      .appendingPathComponent(revisionName, isDirectory: true)
      .appendingPathComponent("manifest.json")
    guard FileManager.default.fileExists(atPath: manifestURL.path) else {
      return nil
    }
    let data = try Data(contentsOf: manifestURL)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try decoder.decode(ArchiveManifest.self, from: data)
  }

  // MARK: - Pilot & Backfill Execution

  public func runPilot(albumName: String? = nil) async throws -> PilotRunReport {
    let targetAlbum = albumName ?? (config.pilotAlbumName.isEmpty ? nil : config.pilotAlbumName)
    let previousState = state
    state = .syncing
    activeOperation = "Running Pilot\(targetAlbum.map { " on '\($0)'" } ?? "")..."
    emitProgress(
      phase: activeOperation ?? "Running Pilot...", processedInRun: 0, bytesTransferredInRun: 0)
    do {
      let report = try await syncBatch(albumName: targetAlbum, maxAssetsToExport: nil)
      activeOperation = nil
      if state == .syncing {
        state = previousState == .idle ? .idle : .running
      }
      emitProgress(
        phase: "Pilot complete",
        processedInRun: report.revisionsCreated + report.skippedIdentical,
        bytesTransferredInRun: 0
      )
      return report
    } catch {
      activeOperation = nil
      if state == .syncing {
        state = isPaused ? .paused : (isRunning ? .running : .idle)
      }
      throw error
    }
  }

  public func captureBaselineInventory(albumName: String? = nil) async throws -> Int {
    let auth = await ensurePhotosAuthorized()
    guard auth.canReadAssets else {
      state = .permissionDenied
      lastError = permissionErrorMessage(for: auth)
      throw PhotosExtractionError.permissionDenied
    }

    let assets = try await library.fetchAssets(albumName: albumName)
    let seenIDs = Set(assets.map(\.localIdentifier))
    for asset in assets {
      let exclusion = exclusionReason(for: asset)
      try inventoryStore.upsertDiscoveredAsset(asset, exclusionReason: exclusion)
    }
    let retained = try inventoryStore.markMissingAssetsRetained(seenAssetIDs: seenIDs)
    if retained > 0 {
      emit(.info, "Marked \(retained) source-deleted asset(s) as retained in archive")
    }
    return assets.count
  }

  public func runBoundedBackfill(
    albumName: String? = nil,
    batchSize: Int? = nil,
    recordCheckpointCrashCheck: Bool = true,
    start: PhotosBackfillStart = .automatic
  ) async throws -> PilotRunReport {
    if recordCheckpointCrashCheck,
      let existingCP = try inventoryStore.loadBackfillCheckpoint()
    {
      if start == .automatic && !existingCP.shouldAutoResume {
        state = .paused
        activeOperation = PhotosBackfillError.recoveryRequired.errorDescription
        lastError = nil
        emitProgress(
          phase: activeOperation ?? "Paused", processedInRun: 0, bytesTransferredInRun: 0)
        throw PhotosBackfillError.recoveryRequired
      }
      // A manual attempt may proceed, but a crash before progress must leave the guard armed.
      var nextCP = existingCP
      if existingCP.cleanlyInterrupted {
        nextCP.consecutiveUncleanStarts = 0
      } else if existingCP.shouldAutoResume {
        nextCP.consecutiveUncleanStarts += 1
      }
      nextCP.cleanlyInterrupted = false
      nextCP.updatedAt = Date()
      try inventoryStore.saveBackfillCheckpoint(nextCP)
    } else if recordCheckpointCrashCheck {
      try inventoryStore.saveBackfillCheckpoint(
        PhotosBackfillCheckpoint(
          cursorOffset: 0,
          startedAt: Date(),
          updatedAt: Date(),
          cleanlyInterrupted: false,
          consecutiveUncleanStarts: 0,
          processedCount: 0
        )
      )
    }

    trackingBackfill = recordCheckpointCrashCheck
    defer { trackingBackfill = false }
    do {
      try Task.checkCancellation()
      return try await performBackfill(
        albumName: albumName, batchSize: batchSize,
        recordCheckpointCrashCheck: recordCheckpointCrashCheck)
    } catch {
      // Permission, storage and other handled errors are not process crashes.
      if recordCheckpointCrashCheck { try? inventoryStore.markBackfillInterruptedCleanly() }
      throw error
    }
  }

  /// Unavailable storage must never redirect a copy. Keep the saved primary
  /// pending, and only deliver to the other explicitly selected destinations.
  private func preparePrimaryForCopy(recover: Bool = true) async throws -> Bool {
    do {
      _ = try await primaryDestination.ensureArchiveIdentity()
    } catch {
      try Task.checkCancellation()
      if let failure = error as? DestinationError { applyDestinationError(failure) }
      guard !secondaryDestinations.isEmpty else { throw error }
      emit(.warning, "Couldn’t open \(primaryDestination.name). Continuing other copies.")
      return false
    }
    // A live event can arrive while a backfill owns an in-flight intent.
    if recover { try await recoverPendingIntents() }
    return true
  }

  private func performBackfill(
    albumName: String?, batchSize: Int?, recordCheckpointCrashCheck: Bool
  ) async throws -> PilotRunReport {
    state = .syncing
    activeOperation = "Checking Photos access & destination health..."
    emitProgress(
      phase: activeOperation ?? "Starting backfill...", processedInRun: 0, bytesTransferredInRun: 0)

    let auth = await ensurePhotosAuthorized()
    guard auth.canReadAssets else {
      state = .permissionDenied
      let msg = permissionErrorMessage(for: auth)
      lastError = msg
      activeOperation = nil
      emit(.warning, msg)
      emitProgress(phase: "Permission needed", processedInRun: 0, bytesTransferredInRun: 0)
      throw PhotosExtractionError.permissionDenied
    }

    let primaryReady = try await preparePrimaryForCopy()

    activeOperation = "Scanning Apple Photos library..."
    emitProgress(
      phase: "Scanning Apple Photos library...", processedInRun: 0, bytesTransferredInRun: 0)

    // O(N) baseline capture once up front instead of re-fetching on every batch
    let allAssets = try await library.fetchAssets(albumName: albumName)
    let seenIDs = Set(allAssets.map(\.localIdentifier))
    let retainedCount = try inventoryStore.markMissingAssetsRetained(seenAssetIDs: seenIDs)

    var combinedSkipped = 0
    var combinedExcluded = 0
    var candidates: [PhotosAssetDescriptor] = []
    candidates.reserveCapacity(allAssets.count)

    for asset in allAssets {
      if let exclusion = exclusionReason(for: asset) {
        try inventoryStore.upsertDiscoveredAsset(asset, exclusionReason: exclusion)
        try inventoryStore.recordExcluded(assetID: asset.localIdentifier, reason: exclusion)
        combinedExcluded += 1
        continue
      }

      let existing = try inventoryStore.asset(id: asset.localIdentifier)
      if let existing,
        existing.status == .verified,
        let revName = existing.currentRevisionName,
        let verifiedAt = existing.lastVerifiedAt,
        asset.modificationDate <= verifiedAt,
        (try? inventoryStore.isRevisionDelivered(
          assetID: asset.localIdentifier,
          revisionName: revName,
          destinationID: primaryDestination.id
        )) == true,
        secondaryDestinations.allSatisfy({ dest in
          (try? inventoryStore.isRevisionDelivered(
            assetID: asset.localIdentifier,
            revisionName: revName,
            destinationID: dest.id
          )) == true
        })
      {
        try inventoryStore.upsertDiscoveredAsset(asset, exclusionReason: nil)
        combinedSkipped += 1
        continue
      }

      try inventoryStore.upsertDiscoveredAsset(asset, exclusionReason: nil)
      candidates.append(asset)
    }

    if config.allowNetworkDownloadForCloudOriginals {
      candidates = PhotosCloudDownloadGovernor.prioritizeCandidates(candidates)
    }

    let limit = max(1, batchSize ?? config.batchSize)
    var created = 0
    var pending = 0
    var conflicts = 0
    var secOK = 0
    var secFail = 0
    var bytesTransferred: Int64 = 0
    var processedInRun = 0
    var batchCount = 0
    let runStart = Date()

    let totalToProcess = candidates.count
    liveTotalCount = allAssets.count

    if candidates.isEmpty {
      if recordCheckpointCrashCheck { try inventoryStore.clearBackfillCheckpoint() }
      state = isRunning ? .running : .idle
      activeOperation = nil
      liveItemsPerMinute = nil
      liveBytesPerSecond = nil
      liveETA = nil
      emitProgress(phase: "Up to date", processedInRun: 0, bytesTransferredInRun: 0)
      return PilotRunReport(
        scannedAssets: allAssets.count,
        revisionsCreated: 0,
        skippedIdentical: combinedSkipped,
        excludedAssets: combinedExcluded,
        pendingAssets: 0,
        conflictAssets: 0,
        secondaryDeliveriesSucceeded: 0,
        secondaryDeliveriesFailed: 0,
        retainedDeletedAssets: retainedCount
      )
    }

    var wasInterruptedCleanly = false
    var transferStart: Date? = nil

    do {
      for (index, asset) in candidates.enumerated() {
        try Task.checkCancellation()

        if isPaused {
          wasInterruptedCleanly = true
          state = .paused
          activeOperation = "Paused by user (\(index)/\(totalToProcess))"
          emitProgress(
            phase: activeOperation ?? "Paused",
            processedInRun: processedInRun,
            bytesTransferredInRun: bytesTransferred
          )
          break
        }

        if let guardPause = SystemPowerMonitor.activePauseState(for: throttleConfig) {
          wasInterruptedCleanly = true
          state = guardPause
          activeOperation = "\(guardPause.displayLabel) (\(index)/\(totalToProcess))"
          emitProgress(
            phase: activeOperation ?? guardPause.displayLabel,
            processedInRun: processedInRun,
            bytesTransferredInRun: bytesTransferred
          )
          emit(.info, "Backfill paused cleanly: \(guardPause.displayLabel)")
          break
        }

        await waitForLivePriority()

        let currentBatchNum = (index / limit) + 1
        let filename = asset.resources.first?.originalFilename ?? asset.shortID
        activeOperation = "Batch \(currentBatchNum) · \(index + 1)/\(totalToProcess) (\(filename))"

        let (single, itemBytes) = try await exportOrSkipSingleAssetMeasured(
          asset, primaryReady: primaryReady)
        if single.revisionsCreated > 0 && transferStart == nil {
          transferStart = Date()
        }
        created += single.revisionsCreated
        combinedSkipped += single.skippedIdentical
        pending += single.pendingAssets
        conflicts += single.conflictAssets
        secOK += single.secondaryDeliveriesSucceeded
        secFail += single.secondaryDeliveriesFailed
        bytesTransferred += itemBytes
        processedInRun += 1
        batchCount += 1

        let elapsed = max(0.2, Date().timeIntervalSince(runStart))
        let remaining = max(0, totalToProcess - (index + 1))

        let itemsPerMin: Double
        let bytesPerSec: Double?
        let eta: TimeInterval?
        let phaseText: String

        if created == 0 && bytesTransferred == 0 {
          // Purely scanning/verifying already-synced or iCloud-deferred items;
          // avoid showing a misleading transfer ETA based on skip speed.
          itemsPerMin = (Double(processedInRun) / elapsed) * 60.0
          bytesPerSec = nil
          eta = nil
          phaseText =
            "Checking synced items · batch \(currentBatchNum) (\(index + 1)/\(totalToProcess))"
        } else {
          let transferElapsed = max(0.5, Date().timeIntervalSince(transferStart ?? runStart))
          itemsPerMin = (Double(created) / transferElapsed) * 60.0
          bytesPerSec = Double(bytesTransferred) / transferElapsed
          eta = itemsPerMin > 0 ? (Double(remaining) / itemsPerMin) * 60.0 : nil
          phaseText =
            "Uploading batch \(currentBatchNum) (\(index + 1)/\(totalToProcess) · \(created) transferred)"
        }

        liveItemsPerMinute = itemsPerMin
        liveBytesPerSecond = bytesPerSec
        liveETA = eta

        try await rateLimiter.paceItem(config: throttleConfig, bytesTransferred: itemBytes)

        emitProgress(
          phase: phaseText,
          processedInRun: processedInRun,
          bytesTransferredInRun: bytesTransferred,
          itemsPerMinute: itemsPerMin,
          bytesPerSecond: bytesPerSec,
          estimatedSecondsRemaining: eta,
          currentAssetFilename: filename
        )

        if batchCount >= limit {
          batchCount = 0
          if recordCheckpointCrashCheck, var cp = try inventoryStore.loadBackfillCheckpoint() {
            cp.cursorOffset += limit
            cp.processedCount += limit
            cp.consecutiveUncleanStarts = 0
            cp.updatedAt = Date()
            try inventoryStore.saveBackfillCheckpoint(cp)
          }
          if throttleConfig.batchCooldownSeconds > 0 && (index + 1) < candidates.count {
            state = .pausedRateLimit
            let cooldownSec = Int(throttleConfig.batchCooldownSeconds.rounded())
            activeOperation = "Cooling down (\(cooldownSec)s) between batches..."
            emitProgress(
              phase: activeOperation ?? "Cooling down...",
              processedInRun: processedInRun,
              bytesTransferredInRun: bytesTransferred,
              itemsPerMinute: itemsPerMin,
              bytesPerSecond: bytesPerSec,
              estimatedSecondsRemaining: eta
            )
            try await rateLimiter.paceBatchCooldown(config: throttleConfig)
            state = .syncing
          }
        }
      }
    } catch is CancellationError {
      state = isPaused ? .paused : (isRunning ? .running : .idle)
      activeOperation = isPaused ? "Paused by user" : nil
      liveItemsPerMinute = nil
      liveBytesPerSecond = nil
      liveETA = nil
      emitProgress(
        phase: isPaused ? "Paused" : "Stopped",
        processedInRun: processedInRun,
        bytesTransferredInRun: bytesTransferred
      )
      throw CancellationError()
    }

    if wasInterruptedCleanly {
      if recordCheckpointCrashCheck { try inventoryStore.markBackfillInterruptedCleanly() }
    } else {
      if recordCheckpointCrashCheck { try inventoryStore.clearBackfillCheckpoint() }
      state = isRunning ? .running : .idle
      activeOperation = nil
      liveItemsPerMinute = nil
      liveBytesPerSecond = nil
      liveETA = nil
      let finalPhase =
        pending > 0
        ? "Backfill paused — \(pending) items pending"
        : "Backfill complete"
      emitProgress(
        phase: finalPhase,
        processedInRun: processedInRun,
        bytesTransferredInRun: bytesTransferred
      )
    }

    lastActivityAt = Date()
    if pending == 0 && conflicts == 0 {
      lastError = nil
    }

    return PilotRunReport(
      scannedAssets: allAssets.count,
      revisionsCreated: created,
      skippedIdentical: combinedSkipped,
      excludedAssets: combinedExcluded,
      pendingAssets: pending,
      conflictAssets: conflicts,
      secondaryDeliveriesSucceeded: secOK,
      secondaryDeliveriesFailed: secFail,
      retainedDeletedAssets: retainedCount
    )
  }

  public func processLiveChanges(localIdentifiers: [String]) async throws -> PilotRunReport {
    activeLiveCount += 1
    defer { activeLiveCount = max(0, activeLiveCount - 1) }

    let targetIDs = Set(localIdentifiers)
    let all = try await library.fetchAssets(albumName: nil)
    let matched = targetIDs.isEmpty ? all : all.filter { targetIDs.contains($0.localIdentifier) }

    var created = 0
    var skipped = 0
    var pending = 0
    var conflicts = 0
    var excluded = 0
    var secOK = 0
    var secFail = 0

    let primaryReady = matched.isEmpty ? true : try await preparePrimaryForCopy(recover: false)
    for asset in matched {
      try Task.checkCancellation()
      let exclusion = exclusionReason(for: asset)
      try inventoryStore.upsertDiscoveredAsset(asset, exclusionReason: exclusion)
      if let exclusion {
        try inventoryStore.recordExcluded(assetID: asset.localIdentifier, reason: exclusion)
        excluded += 1
        continue
      }
      let (res, _) = try await exportOrSkipSingleAssetMeasured(asset, primaryReady: primaryReady)
      created += res.revisionsCreated
      skipped += res.skippedIdentical
      pending += res.pendingAssets
      conflicts += res.conflictAssets
      excluded += res.excludedAssets
      secOK += res.secondaryDeliveriesSucceeded
      secFail += res.secondaryDeliveriesFailed
    }

    if targetIDs.isEmpty {
      _ = try inventoryStore.markMissingAssetsRetained(
        seenAssetIDs: Set(all.map(\.localIdentifier)))
    }

    return PilotRunReport(
      scannedAssets: matched.count,
      revisionsCreated: created,
      skippedIdentical: skipped,
      excludedAssets: excluded,
      pendingAssets: pending,
      conflictAssets: conflicts,
      secondaryDeliveriesSucceeded: secOK,
      secondaryDeliveriesFailed: secFail
    )
  }

  private func waitForLivePriority() async {
    while activeLiveCount > 0 && !Task.isCancelled {
      try? await Task.sleep(nanoseconds: 100_000_000)
    }
  }

  public func syncBatch(albumName: String?, maxAssetsToExport: Int?) async throws -> PilotRunReport
  {
    let auth = await ensurePhotosAuthorized()
    guard auth.canReadAssets else {
      state = .permissionDenied
      let msg = permissionErrorMessage(for: auth)
      lastError = msg
      emit(.warning, msg)
      throw PhotosExtractionError.permissionDenied
    }

    let primaryReady = try await preparePrimaryForCopy()

    let rawAssets = try await library.fetchAssets(albumName: albumName)
    let seenIDs = Set(rawAssets.map(\.localIdentifier))
    let retainedCount = try inventoryStore.markMissingAssetsRetained(seenAssetIDs: seenIDs)
    let assets =
      config.allowNetworkDownloadForCloudOriginals
      ? PhotosCloudDownloadGovernor.prioritizeCandidates(rawAssets)
      : rawAssets

    var created = 0
    var skipped = 0
    var excluded = 0
    var pending = 0
    var conflicts = 0
    var secOK = 0
    var secFail = 0
    var exportedThisBatch = 0

    for asset in assets {
      try Task.checkCancellation()

      if let exclusion = exclusionReason(for: asset) {
        try inventoryStore.upsertDiscoveredAsset(asset, exclusionReason: exclusion)
        try inventoryStore.recordExcluded(assetID: asset.localIdentifier, reason: exclusion)
        excluded += 1
        continue
      }

      try inventoryStore.upsertDiscoveredAsset(asset, exclusionReason: nil)

      if let maxAssetsToExport, exportedThisBatch >= maxAssetsToExport {
        continue
      }

      let (single, _) = try await exportOrSkipSingleAssetMeasured(asset, primaryReady: primaryReady)
      created += single.revisionsCreated
      skipped += single.skippedIdentical
      pending += single.pendingAssets
      conflicts += single.conflictAssets
      secOK += single.secondaryDeliveriesSucceeded
      secFail += single.secondaryDeliveriesFailed
      if single.revisionsCreated > 0 {
        exportedThisBatch += 1
      }
    }

    state = .running
    lastActivityAt = Date()
    if pending == 0 && conflicts == 0 {
      lastError = nil
    }

    return PilotRunReport(
      scannedAssets: assets.count,
      revisionsCreated: created,
      skippedIdentical: skipped,
      excludedAssets: excluded,
      pendingAssets: pending,
      conflictAssets: conflicts,
      secondaryDeliveriesSucceeded: secOK,
      secondaryDeliveriesFailed: secFail,
      retainedDeletedAssets: retainedCount
    )
  }

  private func exportOrSkipSingleAssetMeasured(
    _ asset: PhotosAssetDescriptor, primaryReady: Bool
  ) async throws
    -> (report: PilotRunReport, bytesTransferred: Int64)
  {
    let intentID = UUID().uuidString.lowercased()
    do {
      if config.allowNetworkDownloadForCloudOriginals && asset.hasCloudOnlyResources {
        let decision = await cloudGovernor.evaluateCloudAsset(
          asset,
          configuredMinFreeBytes: stagingManager.minFreeBytes
        )
        if case .deferDiskHeadroom(let reason) = decision {
          let cloudNames = asset.resources
            .filter { !$0.isLocallyAvailable }
            .map(\.archivedFilename)
          try inventoryStore.recordPending(
            assetID: asset.localIdentifier,
            reason: .cloudDeferredDiskHeadroom,
            missingComponents: cloudNames
          )
          if !wasCloudDiskThrottled {
            wasCloudDiskThrottled = true
            emit(.info, reason)
          }
          return (PilotRunReport(scannedAssets: 1, pendingAssets: 1), 0)
        }
        wasCloudDiskThrottled = false
      }

      let stageDir = try await stagingManager.prepareDirectory(intentID: intentID)
      defer { stagingManager.cleanupDirectory(intentID: intentID) }

      // Check empty resources
      if asset.resources.isEmpty {
        try inventoryStore.recordPending(
          assetID: asset.localIdentifier,
          reason: .cloudOriginalMissing,
          missingComponents: ["original"]
        )
        return (PilotRunReport(scannedAssets: 1, pendingAssets: 1), 0)
      }

      var mediaComponents: [ManifestComponent] = []
      var missingComponents: [String] = []
      var stagedBytes: Int64 = 0
      for resource in asset.resources {
        let localFile = stageDir.appendingPathComponent(resource.archivedFilename)
        do {
          try await library.exportResource(
            resource,
            forAssetID: asset.localIdentifier,
            to: localFile,
            allowNetworkAccess: config.allowNetworkDownloadForCloudOriginals
          )
        } catch PhotosExtractionError.cloudOriginalMissing(let missing) {
          missingComponents.append(
            contentsOf: missing.isEmpty ? [resource.archivedFilename] : missing)
          continue
        }
        let sha = try DigestUtils.sha256Hex(fileURL: localFile)
        let attrs = try FileManager.default.attributesOfItem(atPath: localFile.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        stagedBytes += size
        mediaComponents.append(
          ManifestComponent(
            role: resource.kind.rawValue,
            filename: resource.archivedFilename,
            byteSize: size,
            sha256: sha,
            uti: resource.uti,
            originalFilename: resource.originalFilename
          )
        )
      }
      if !missingComponents.isEmpty {
        throw PhotosExtractionError.cloudOriginalMissing(missingComponents: missingComponents)
      }

      if config.allowNetworkDownloadForCloudOriginals && asset.hasCloudOnlyResources {
        let cloudFileNames = Set(
          asset.resources.filter { !$0.isLocallyAvailable }.map(\.archivedFilename))
        let cloudBytes =
          mediaComponents
          .filter { cloudFileNames.contains($0.filename) }
          .reduce(0) { $0 + $1.byteSize }
        await cloudGovernor.recordCloudDownload(
          bytes: cloudBytes > 0 ? cloudBytes : stagedBytes,
          configuredMinFreeBytes: stagingManager.minFreeBytes
        )
      }

      let fingerprint = try SidecarWriter.computeRevisionFingerprint(
        asset: asset,
        componentDigests: mediaComponents
      )

      let existingRecord = try inventoryStore.asset(id: asset.localIdentifier)
      let relativeDir = existingRecord?.relativeAssetDir ?? asset.relativeArchiveDirectory

      // Route changes are not content changes. Keep the revision stable when a
      // previously blocked destination catches up or the primary changes.
      let sameRevision =
        existingRecord?.currentFingerprint == fingerprint
        && existingRecord?.currentRevisionName != nil
      let nextRevNum = (existingRecord?.currentRevisionNumber ?? 0) + (sameRevision ? 0 : 1)
      let revName = SidecarWriter.revisionDirectoryName(
        revisionNumber: nextRevNum, fingerprint: fingerprint)

      let manifest = try SidecarWriter.writeSidecarAndManifest(
        for: asset,
        stagedDirectory: stageDir,
        exportedMediaComponents: mediaComponents,
        revisionNumber: nextRevNum,
        fingerprint: fingerprint
      )

      var allFilenames = mediaComponents.map(\.filename)
      allFilenames.append(contentsOf: ["metadata.xmp", "manifest.json"])

      let stagedRevision = StagedRevision(
        assetID: asset.localIdentifier,
        revisionName: revName,
        revisionNumber: nextRevNum,
        fingerprint: fingerprint,
        directoryURL: stageDir,
        filenames: allFilenames,
        manifest: manifest
      )

      if !primaryReady {
        if sameRevision,
          try inventoryStore.isRevisionDelivered(
            assetID: asset.localIdentifier, revisionName: revName,
            destinationID: primaryDestination.id)
        {
          // An offline check cannot invalidate a previously verified delivery.
          let (completed, failed) = await fanOutToSecondaries(
            asset: asset, relativeAssetDir: relativeDir, revisionName: revName,
            stagedDir: stagedRevision)
          return (
            PilotRunReport(
              scannedAssets: 1, skippedIdentical: 1,
              secondaryDeliveriesSucceeded: completed, secondaryDeliveriesFailed: failed), 0
          )
        }
        return try await deliverIndependentCopies(
          asset: asset, relativeDir: relativeDir, staged: stagedRevision, bytes: stagedBytes)
      }
      if sameRevision,
        let latest = try? await primaryDestination.readLatestPointer(relativeAssetDir: relativeDir),
        latest.currentRevision == revName, latest.revisionFingerprint == fingerprint
      {
        // Additional copies must come from the selected source. Reading the
        // primary archive may be blocked and it may contain different edits.
        if existingRecord?.status != .verified
          || (try? inventoryStore.isRevisionDelivered(
            assetID: asset.localIdentifier, revisionName: revName,
            destinationID: primaryDestination.id
          )) != true
        {
          try inventoryStore.recordVerifiedRevision(
            assetID: asset.localIdentifier, relativeAssetDir: relativeDir,
            manifest: manifest, destinationID: primaryDestination.id)
        }
        let (ok, failed) = await fanOutToSecondaries(
          asset: asset, relativeAssetDir: relativeDir,
          revisionName: revName, stagedDir: stagedRevision)
        return (
          PilotRunReport(
            scannedAssets: 1, skippedIdentical: 1,
            secondaryDeliveriesSucceeded: ok, secondaryDeliveriesFailed: failed), 0
        )
      }

      let intent = PublicationIntentRecord(
        intentID: intentID,
        pipelineID: id,
        assetID: asset.localIdentifier,
        relativeAssetDir: relativeDir,
        revisionName: revName,
        revisionNumber: nextRevNum,
        fingerprint: fingerprint,
        destinationID: primaryDestination.id,
        tempRelativePath: "\(relativeDir)/.tmp.\(intentID)",
        finalRelativePath: "\(relativeDir)/\(revName)",
        state: .stagingComplete
      )
      try journal.recordIntent(intent)

      // Publish with bounded transient retry for mid-copy disconnects
      let maxAttempts = max(1, min(throttleConfig.maxRetryAttempts, 10))
      var lastOutcome: PublishOutcome?
      var attempt = 0
      while true {
        attempt += 1
        do {
          lastOutcome = try await primaryDestination.publishRevision(
            stagedRevision,
            relativeAssetDir: relativeDir,
            intentID: intentID,
            journal: journal,
            faultInjector: faultInjector
          )
          break
        } catch let sim as SimulatedFaultError {
          switch sim {
          case .disconnectedMidCopy:
            await primaryDestination.cleanupTemp(relativeAssetDir: relativeDir, intentID: intentID)
            if attempt < 3 {
              let delayNs = UInt64(retryDelaySeconds * Double(attempt) * 1_000_000_000)
              try? await Task.sleep(nanoseconds: delayNs)
              continue
            }
            try? journal.updateState(
              intentID: intentID, state: .failed, errorMessage: sim.localizedDescription)
            try inventoryStore.recordPending(
              assetID: asset.localIdentifier, reason: .destinationOffline)
            state = .destinationOffline
            lastError = sim.localizedDescription
            throw sim
          case .beforePublish, .afterPublishBeforeCommit:
            // Preserve crash simulation semantics directly without catching
            throw sim
          default:
            throw sim
          }
        } catch let destErr as DestinationError {
          if case .disconnectedMidCopy = destErr, attempt < maxAttempts {
            await primaryDestination.cleanupTemp(relativeAssetDir: relativeDir, intentID: intentID)
            let delayNs = UInt64(retryDelaySeconds * Double(attempt) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: delayNs)
            continue
          }
          try? journal.updateState(
            intentID: intentID, state: .failed, errorMessage: destErr.localizedDescription)
          applyDestinationError(destErr)
          if !secondaryDestinations.isEmpty {
            return try await deliverIndependentCopies(
              asset: asset, relativeDir: relativeDir, staged: stagedRevision, bytes: stagedBytes)
          }
          try inventoryStore.recordPending(
            assetID: asset.localIdentifier, reason: .destinationOffline)
          throw destErr
        } catch {
          try Task.checkCancellation()
          guard !secondaryDestinations.isEmpty else { throw error }
          try journal.updateState(
            intentID: intentID, state: .failed, errorMessage: error.localizedDescription)
          return try await deliverIndependentCopies(
            asset: asset, relativeDir: relativeDir, staged: stagedRevision, bytes: stagedBytes)
        }
      }

      guard let outcome = lastOutcome else {
        return (PilotRunReport(scannedAssets: 1, pendingAssets: 1), 0)
      }

      switch outcome {
      case .published(_, let verifiedAt):
        try inventoryStore.recordVerifiedRevision(
          assetID: asset.localIdentifier,
          relativeAssetDir: relativeDir,
          manifest: manifest,
          destinationID: primaryDestination.id,
          verifiedAt: verifiedAt
        )
        try journal.updateState(intentID: intentID, state: .verified)
        emit(.relayed, "Archived \(asset.shortID) -> \(relativeDir)/\(revName)")
        let (sOK, sFail) = await fanOutToSecondaries(
          asset: asset,
          relativeAssetDir: relativeDir,
          revisionName: revName,
          stagedDir: stagedRevision
        )
        return (
          PilotRunReport(
            scannedAssets: 1,
            revisionsCreated: 1,
            secondaryDeliveriesSucceeded: sOK,
            secondaryDeliveriesFailed: sFail
          ),
          stagedBytes
        )

      case .alreadyPresentIdentical:
        try inventoryStore.recordVerifiedRevision(
          assetID: asset.localIdentifier,
          relativeAssetDir: relativeDir,
          manifest: manifest,
          destinationID: primaryDestination.id
        )
        try journal.updateState(intentID: intentID, state: .verified)
        let (ok, failed) = await fanOutToSecondaries(
          asset: asset, relativeAssetDir: relativeDir,
          revisionName: revName, stagedDir: stagedRevision)
        return (
          PilotRunReport(
            scannedAssets: 1, skippedIdentical: 1,
            secondaryDeliveriesSucceeded: ok, secondaryDeliveriesFailed: failed), 0
        )

      case .conflict(let path, let reason):
        let msg = "Destination conflict at \(path): \(reason)"
        try journal.updateState(intentID: intentID, state: .conflict, errorMessage: msg)
        emit(.warning, msg)
        return try await deliverIndependentCopies(
          asset: asset, relativeDir: relativeDir, staged: stagedRevision, bytes: stagedBytes,
          conflict: msg)
      }
    } catch let err as PhotosExtractionError {
      switch err {
      case .cloudOriginalMissing(let missing):
        try inventoryStore.recordPending(
          assetID: asset.localIdentifier,
          reason: .cloudOriginalMissing,
          missingComponents: missing
        )
        emit(
          .warning,
          "Pending cloud-only asset \(asset.shortID): missing \(missing.joined(separator: ", "))")
        return (PilotRunReport(scannedAssets: 1, pendingAssets: 1), 0)
      case .permissionDenied:
        state = .permissionDenied
        lastError = err.localizedDescription
        throw err
      case .exportFailed(let detail):
        try inventoryStore.recordPending(
          assetID: asset.localIdentifier,
          reason: .transientError,
          missingComponents: []
        )
        emit(.warning, "Asset \(asset.shortID) export pending: \(detail)")
        return (PilotRunReport(scannedAssets: 1, pendingAssets: 1), 0)
      }
    } catch let err as StagingError {
      applyStagingError(err)
      try? inventoryStore.recordPending(assetID: asset.localIdentifier, reason: .diskFull)
      throw err
    } catch let err as POSIXError where err.code == .ENOSPC {
      let stagingErr = StagingError.diskFull(
        availableBytes: 0, requiredFloorBytes: stagingManager.minFreeBytes)
      applyStagingError(stagingErr)
      try? inventoryStore.recordPending(assetID: asset.localIdentifier, reason: .diskFull)
      throw stagingErr
    }
  }

  private func deliverIndependentCopies(
    asset: PhotosAssetDescriptor, relativeDir: String, staged: StagedRevision, bytes: Int64,
    conflict: String? = nil
  ) async throws -> (PilotRunReport, Int64) {
    try Task.checkCancellation()
    let (completed, failed) = await fanOutToSecondaries(
      asset: asset, relativeAssetDir: relativeDir, revisionName: staged.revisionName,
      stagedDir: staged, saveRevision: true)
    try inventoryStore.recordDeliveryStatus(
      assetID: asset.localIdentifier, revisionName: staged.revisionName,
      destinationID: primaryDestination.id, status: conflict == nil ? "failed" : "conflict",
      errorMessage: conflict ?? "Destination unavailable")
    if let conflict {
      try inventoryStore.recordConflict(assetID: asset.localIdentifier, reason: conflict)
    } else {
      try inventoryStore.recordPending(assetID: asset.localIdentifier, reason: .destinationOffline)
    }
    return (
      PilotRunReport(
        scannedAssets: 1, pendingAssets: conflict == nil ? 1 : 0,
        conflictAssets: conflict == nil ? 0 : 1,
        secondaryDeliveriesSucceeded: completed, secondaryDeliveriesFailed: failed),
      completed == 0 ? 0 : bytes
    )
  }

  private func fanOutToSecondaries(
    asset: PhotosAssetDescriptor,
    relativeAssetDir: String,
    revisionName: String,
    stagedDir: StagedRevision, saveRevision: Bool = false
  ) async -> (succeeded: Int, failed: Int) {
    guard !secondaryDestinations.isEmpty else { return (0, 0) }
    var okCount = 0
    var failCount = 0

    for dest in secondaryDestinations {
      if Task.isCancelled || isPaused { break }
      if (try? inventoryStore.isRevisionDelivered(
        assetID: asset.localIdentifier, revisionName: revisionName, destinationID: dest.id)) == true
      {
        continue
      }

      do {
        let secIntentID = "sec-\(UUID().uuidString.lowercased())"
        let outcome = try await dest.publishRevision(
          stagedDir,
          relativeAssetDir: relativeAssetDir,
          intentID: secIntentID,
          journal: nil,
          faultInjector: nil
        )
        switch outcome {
        case .published, .alreadyPresentIdentical:
          if saveRevision && okCount == 0, let manifest = stagedDir.manifest {
            try inventoryStore.recordVerifiedRevision(
              assetID: asset.localIdentifier, relativeAssetDir: relativeAssetDir,
              manifest: manifest, destinationID: dest.id)
          } else {
            try inventoryStore.recordDeliveryStatus(
              assetID: asset.localIdentifier,
              revisionName: revisionName,
              destinationID: dest.id,
              status: "verified",
              verifiedAt: Date()
            )
          }
          okCount += 1
        case .conflict(_, let reason):
          try? inventoryStore.recordDeliveryStatus(
            assetID: asset.localIdentifier,
            revisionName: revisionName,
            destinationID: dest.id,
            status: "conflict",
            errorMessage: reason
          )
          failCount += 1
        }
      } catch {
        try? inventoryStore.recordDeliveryStatus(
          assetID: asset.localIdentifier,
          revisionName: revisionName,
          destinationID: dest.id,
          status: "failed",
          errorMessage: error.localizedDescription
        )
        failCount += 1
      }
    }
    return (okCount, failCount)
  }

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

  private func exclusionReason(for asset: PhotosAssetDescriptor) -> String? {
    if config.excludeHidden && asset.isHidden {
      return "hidden_asset"
    }
    if config.excludeTrashed && asset.isTrashed {
      return "trashed_asset"
    }
    for excluded in config.excludedAlbumNames where asset.albumNames.contains(excluded) {
      return "excluded_album:\(excluded)"
    }
    return nil
  }

  private func recoverAfterPause() async throws -> Bool {
    _ = try await stagingManager.checkAvailableSpace()
    _ = try await primaryDestination.checkHealth()
    state = .running
    lastError = nil
    return true
  }

  private func applyStagingError(_ err: StagingError) {
    state = .pausedDiskFull
    lastError = err.localizedDescription
    emit(.error, err.localizedDescription)
  }

  private func applyDestinationError(_ err: DestinationError) {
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

  private func emit(_ level: PipelineEvent.Level, _ summary: String) {
    lastActivityAt = Date()
    onEvent?(PipelineEvent(pipelineID: id, level: level, summary: summary))
  }

  private func emitProgress(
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
