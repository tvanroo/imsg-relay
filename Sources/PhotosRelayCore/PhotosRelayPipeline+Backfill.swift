import Foundation
import RelayCore

extension PhotosRelayPipeline {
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
}

extension PhotosRelayPipeline {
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
}
