import Foundation
import RelayCore

extension PhotosRelayPipeline {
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

  /// Unavailable storage must never redirect a copy. Keep the saved primary
  /// pending, and only deliver to the other explicitly selected destinations.
  func preparePrimaryForCopy(recover: Bool = true) async throws -> Bool {
    do {
      _ = try await primaryDestination.ensureArchiveIdentity()
    } catch {
      try Task.checkCancellation()
      if let failure = error as? DestinationError {
        applyDestinationError(failure)
      } else {
        noteUnavailableStorage(error, id: primaryDestination.id)
      }
      guard !secondaryDestinations.isEmpty else { throw error }
      emit(.warning, "Couldn’t open \(primaryDestination.name). Continuing other copies.")
      return false
    }
    // A live event can arrive while a backfill owns an in-flight intent.
    if recover { try await recoverPendingIntents() }
    return true
  }
}

extension PhotosRelayPipeline {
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

  func waitForLivePriority() async {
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

  func exclusionReason(for asset: PhotosAssetDescriptor) -> String? {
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
}
