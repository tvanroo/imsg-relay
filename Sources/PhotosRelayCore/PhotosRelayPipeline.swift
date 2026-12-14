import Foundation
import RelayCore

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

  private var config: PhotosPipelineConfig
  private var offNASMarkerRootURL: URL?
  private var state: PipelineState = .idle
  private var lastActivityAt: Date?
  private var lastError: String?
  private var isRunning = false
  private var isPaused = false
  private var activeLiveCount = 0
  private var retryDelaySeconds: TimeInterval = 0.2

  public init(
    id: String = "photos_archive",
    library: any PhotosLibraryProviding,
    inventoryStore: PhotosInventoryStore,
    journal: PublicationJournal,
    stagingManager: StagingManager,
    primaryDestination: any ArchiveDestination,
    secondaryDestinations: [any ArchiveDestination] = [],
    config: PhotosPipelineConfig,
    offNASMarkerRootURL: URL? = nil,
    faultInjector: FaultInjector? = nil,
    retryDelaySeconds: TimeInterval = 0.2,
    onEvent: (@Sendable (PipelineEvent) -> Void)? = nil
  ) {
    self.id = id
    self.library = library
    self.inventoryStore = inventoryStore
    self.journal = journal
    self.stagingManager = stagingManager
    self.primaryDestination = primaryDestination
    self.secondaryDestinations = secondaryDestinations
    self.config = config
    self.offNASMarkerRootURL = offNASMarkerRootURL
    self.faultInjector = faultInjector
    self.retryDelaySeconds = retryDelaySeconds
    self.onEvent = onEvent
  }

  public func updateConfig(_ newConfig: PhotosPipelineConfig) {
    self.config = newConfig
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
    if let cp = try? inventoryStore.loadBackfillCheckpoint() {
      var updated = cp
      updated.cleanlyInterrupted = true
      updated.updatedAt = Date()
      try? inventoryStore.saveBackfillCheckpoint(updated)
    }
    state = .idle
    emit(.info, "Photos archive pipeline stopped cleanly")
  }

  public func handleSystemSleep() async {
    if let cp = try? inventoryStore.loadBackfillCheckpoint() {
      var updated = cp
      updated.cleanlyInterrupted = true
      updated.updatedAt = Date()
      try? inventoryStore.saveBackfillCheckpoint(updated)
    }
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
      metrics: metrics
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
    for intent in incomplete {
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
    return try await syncBatch(albumName: targetAlbum, maxAssetsToExport: nil)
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
    recordCheckpointCrashCheck: Bool = true
  ) async throws -> PilotRunReport {
    if recordCheckpointCrashCheck,
      let existingCP = try inventoryStore.loadBackfillCheckpoint()
    {
      if !existingCP.shouldAutoResume {
        state = .paused
        lastError = "Backfill auto-resume paused after repeated unclean interruptions."
        throw StagingError.writeFailed(lastError ?? "Backfill crash-loop guard triggered")
      }
      var nextCP = existingCP
      if !existingCP.cleanlyInterrupted {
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

    let limit = batchSize ?? config.batchSize
    var combined = PilotRunReport()
    var batchNumber = 0
    while true {
      try Task.checkCancellation()
      await waitForLivePriority()
      batchNumber += 1
      let report = try await syncBatch(albumName: albumName, maxAssetsToExport: limit)
      combined = PilotRunReport(
        scannedAssets: max(combined.scannedAssets, report.scannedAssets),
        revisionsCreated: combined.revisionsCreated + report.revisionsCreated,
        skippedIdentical: combined.skippedIdentical + report.skippedIdentical,
        excludedAssets: report.excludedAssets,
        pendingAssets: report.pendingAssets,
        conflictAssets: report.conflictAssets,
        secondaryDeliveriesSucceeded: combined.secondaryDeliveriesSucceeded
          + report.secondaryDeliveriesSucceeded,
        secondaryDeliveriesFailed: combined.secondaryDeliveriesFailed
          + report.secondaryDeliveriesFailed,
        retainedDeletedAssets: combined.retainedDeletedAssets + report.retainedDeletedAssets
      )

      if recordCheckpointCrashCheck, var cp = try inventoryStore.loadBackfillCheckpoint() {
        cp.cursorOffset += report.revisionsCreated + report.skippedIdentical
        cp.processedCount += report.revisionsCreated + report.skippedIdentical
        cp.consecutiveUncleanStarts = 0
        cp.updatedAt = Date()
        try inventoryStore.saveBackfillCheckpoint(cp)
      }

      if report.revisionsCreated == 0 {
        break
      }
      if batchNumber > 10_000 { break }
    }

    try? inventoryStore.clearBackfillCheckpoint()
    return combined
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

    for asset in matched {
      let res = try await exportOrSkipSingleAsset(asset)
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

    do {
      _ = try await primaryDestination.ensureArchiveIdentity()
    } catch let err as DestinationError {
      applyDestinationError(err)
      throw err
    }

    try await recoverPendingIntents()

    let assets = try await library.fetchAssets(albumName: albumName)
    let seenIDs = Set(assets.map(\.localIdentifier))
    let retainedCount = try inventoryStore.markMissingAssetsRetained(seenAssetIDs: seenIDs)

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

      let single = try await exportOrSkipSingleAsset(asset)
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

  private func exportOrSkipSingleAsset(_ asset: PhotosAssetDescriptor) async throws
    -> PilotRunReport
  {
    let intentID = UUID().uuidString.lowercased()
    do {
      let stageDir = try await stagingManager.prepareDirectory(intentID: intentID)
      defer { stagingManager.cleanupDirectory(intentID: intentID) }

      // Check empty resources
      if asset.resources.isEmpty {
        try inventoryStore.recordPending(
          assetID: asset.localIdentifier,
          reason: .cloudOriginalMissing,
          missingComponents: ["original"]
        )
        return PilotRunReport(scannedAssets: 1, pendingAssets: 1)
      }

      var mediaComponents: [ManifestComponent] = []
      var missingComponents: [String] = []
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

      let fingerprint = try SidecarWriter.computeRevisionFingerprint(
        asset: asset,
        componentDigests: mediaComponents
      )

      let existingRecord = try inventoryStore.asset(id: asset.localIdentifier)
      let relativeDir = existingRecord?.relativeAssetDir ?? asset.relativeArchiveDirectory

      // Deduplication check against inventory + destination latest.json
      if let existingRecord,
        existingRecord.status == .verified,
        existingRecord.currentFingerprint == fingerprint,
        let existingRevName = existingRecord.currentRevisionName,
        let latest = try? await primaryDestination.readLatestPointer(relativeAssetDir: relativeDir),
        latest.currentRevision == existingRevName,
        latest.revisionFingerprint == fingerprint
      {
        // Still fan out to any secondary destination that has not verified this revision yet
        let (sOK, sFail) = await fanOutToSecondaries(
          asset: asset,
          relativeAssetDir: relativeDir,
          revisionName: existingRevName,
          fingerprint: fingerprint,
          stagedDir: nil
        )
        return PilotRunReport(
          scannedAssets: 1,
          skippedIdentical: 1,
          secondaryDeliveriesSucceeded: sOK,
          secondaryDeliveriesFailed: sFail
        )
      }

      let nextRevNum = (existingRecord?.currentRevisionNumber ?? 0) + 1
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
          if case .disconnectedMidCopy = destErr, attempt < 3 {
            await primaryDestination.cleanupTemp(relativeAssetDir: relativeDir, intentID: intentID)
            let delayNs = UInt64(retryDelaySeconds * Double(attempt) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: delayNs)
            continue
          }
          try? journal.updateState(
            intentID: intentID, state: .failed, errorMessage: destErr.localizedDescription)
          applyDestinationError(destErr)
          try inventoryStore.recordPending(
            assetID: asset.localIdentifier, reason: .destinationOffline)
          throw destErr
        }
      }

      guard let outcome = lastOutcome else {
        return PilotRunReport(scannedAssets: 1, pendingAssets: 1)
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
          fingerprint: fingerprint,
          stagedDir: stagedRevision
        )
        return PilotRunReport(
          scannedAssets: 1,
          revisionsCreated: 1,
          secondaryDeliveriesSucceeded: sOK,
          secondaryDeliveriesFailed: sFail
        )

      case .alreadyPresentIdentical:
        try inventoryStore.recordVerifiedRevision(
          assetID: asset.localIdentifier,
          relativeAssetDir: relativeDir,
          manifest: manifest,
          destinationID: primaryDestination.id
        )
        try journal.updateState(intentID: intentID, state: .verified)
        return PilotRunReport(scannedAssets: 1, skippedIdentical: 1)

      case .conflict(let path, let reason):
        let msg = "Destination conflict at \(path): \(reason)"
        try journal.updateState(intentID: intentID, state: .conflict, errorMessage: msg)
        try inventoryStore.recordConflict(assetID: asset.localIdentifier, reason: msg)
        emit(.warning, msg)
        return PilotRunReport(scannedAssets: 1, conflictAssets: 1)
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
        return PilotRunReport(scannedAssets: 1, pendingAssets: 1)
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
        return PilotRunReport(scannedAssets: 1, pendingAssets: 1)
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

  private func fanOutToSecondaries(
    asset: PhotosAssetDescriptor,
    relativeAssetDir: String,
    revisionName: String,
    fingerprint: String,
    stagedDir: StagedRevision?
  ) async -> (succeeded: Int, failed: Int) {
    guard !secondaryDestinations.isEmpty else { return (0, 0) }
    var okCount = 0
    var failCount = 0

    for dest in secondaryDestinations {
      if (try? inventoryStore.isRevisionDelivered(
        assetID: asset.localIdentifier, revisionName: revisionName, destinationID: dest.id)) == true
      {
        continue
      }

      // If no stagedDir was provided (primary was skipped), stage from primary via restoreRevision
      var tempRestoreURL: URL?
      let effectiveStaged: StagedRevision?
      if let stagedDir {
        effectiveStaged = stagedDir
      } else {
        let tmp = stagingManager.rootURL.appendingPathComponent("fanout-\(UUID().uuidString)")
        do {
          try await primaryDestination.restoreRevision(
            relativeAssetDir: relativeAssetDir, revisionName: revisionName, to: tmp)
          tempRestoreURL = tmp
          let manifestData = try Data(contentsOf: tmp.appendingPathComponent("manifest.json"))
          let dec = JSONDecoder()
          dec.dateDecodingStrategy = .iso8601
          let manifest = try dec.decode(ArchiveManifest.self, from: manifestData)
          let files = try FileManager.default.contentsOfDirectory(atPath: tmp.path)
          effectiveStaged = StagedRevision(
            assetID: asset.localIdentifier,
            revisionName: revisionName,
            revisionNumber: manifest.revisionNumber,
            fingerprint: fingerprint,
            directoryURL: tmp,
            filenames: files,
            manifest: manifest
          )
        } catch {
          effectiveStaged = nil
        }
      }
      defer {
        if let tempRestoreURL {
          try? FileManager.default.removeItem(at: tempRestoreURL)
        }
      }

      guard let toSend = effectiveStaged else {
        failCount += 1
        try? inventoryStore.recordDeliveryStatus(
          assetID: asset.localIdentifier,
          revisionName: revisionName,
          destinationID: dest.id,
          status: "failed",
          errorMessage: "Could not prepare revision for secondary copy"
        )
        continue
      }

      do {
        let secIntentID = "sec-\(UUID().uuidString.lowercased())"
        let outcome = try await dest.publishRevision(
          toSend,
          relativeAssetDir: relativeAssetDir,
          intentID: secIntentID,
          journal: nil,
          faultInjector: nil
        )
        switch outcome {
        case .published, .alreadyPresentIdentical:
          try? inventoryStore.recordDeliveryStatus(
            assetID: asset.localIdentifier,
            revisionName: revisionName,
            destinationID: dest.id,
            status: "verified",
            verifiedAt: Date()
          )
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
    state = .destinationOffline
    lastError = err.localizedDescription
    emit(.error, err.localizedDescription)
  }

  private func emit(_ level: PipelineEvent.Level, _ summary: String) {
    lastActivityAt = Date()
    onEvent?(PipelineEvent(pipelineID: id, level: level, summary: summary))
  }
}
