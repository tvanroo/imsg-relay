import Foundation
import RelayCore

extension PhotosRelayPipeline {
  func exportOrSkipSingleAssetMeasured(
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
      let (mediaComponents, stagedBytes) = try await stageResources(for: asset, in: stageDir)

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
        // Staging, cleanup and the retry delay all yield to pause or stop requests.
        try Task.checkCancellation()
        guard !isPaused else { throw CancellationError() }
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
              try await Task.sleep(nanoseconds: delayNs)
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
            try await Task.sleep(nanoseconds: delayNs)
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
          noteUnavailableStorage(error, id: primaryDestination.id)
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
}

extension PhotosRelayPipeline {
  private func stageResources(for asset: PhotosAssetDescriptor, in stageDir: URL) async throws
    -> ([ManifestComponent], Int64)
  {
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
    return (mediaComponents, stagedBytes)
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
        noteUnavailableStorage(error, id: dest.id)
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
}
