import AdditionalSourcesCore
import Foundation
import IMsgCore
import IMsgRelayCore
import PhotosRelayCore
import RelayCore
import SwiftUI

#if os(macOS)
  import AppKit
  import Photos
#endif

extension RelayViewModel {
  func deliverWatchedPhotos(_ ids: [String], pipeline: PhotosRelayPipeline) async -> String? {
    var failure: String?
    do {
      let report = try await pipeline.processLiveChanges(localIdentifiers: ids)
      if report.secondaryDeliveriesFailed > 0 || report.conflictAssets > 0 {
        failure = "Check the affected copies and retry the backup to catch up."
      } else if report.pendingAssets > 0 {
        failure = await pipeline.healthSnapshot().errorMessage
      }
    } catch {
      failure = error.localizedDescription
    }
    let unavailable = await pipeline.takeUnavailableStorage()
    guard !photosBackupPaused else { return nil }
    if !unavailable.isEmpty {
      photosDeferred.liveOffline.formUnion(unavailable.intersection(photoRouteIDs))
      photosDeferred.legacy = false
      return nil
    }
    return failure
  }

  func pausePhotosPipeline() {
    photosThrottleWait = PhotosThrottleWait()
    photosDeferred = PhotosDeferredWork()
    isPhotosPaused = true
    UserDefaults.standard.set(true, forKey: "photosBackfillUserPaused")
    UserDefaults.standard.set(false, forKey: "photosBackfillShouldResume")
    photosPipelineState = .paused
    photosTaskMessage = "Paused by user (checkpoint preserved)"
    if let watcher = watchedPipeline, watcher !== photosPipeline {
      Task { await watcher.setUserPaused(true) }
    }
    if let pipe = photosPipeline {
      Task {
        await pipe.setUserPaused(true)
        await refreshPipelineSnapshots()
      }
    }
    photosTask?.cancel()
    // Keep the task busy until its cancellation handler has finished writing the checkpoint.
  }

  func resumePhotosPipeline() {
    runPhotosBackfill()
  }

  func togglePhotosPause() {
    if photosBackupPaused {
      resumePhotosPipeline()
    } else {
      pausePhotosPipeline()
    }
  }

  func cancelPhotosTask() {
    photosTask?.cancel()
    if isRunningPhotosBackup {
      photosThrottleWait = PhotosThrottleWait()
      photosDeferred = PhotosDeferredWork(stopped: true)
      isPhotosPaused = false
      UserDefaults.standard.set(false, forKey: "photosBackfillShouldResume")
      try? PhotosInventoryStore().clearBackfillCheckpoint()
    }
    photosProgress = nil
    photosPipelineState = multiConfig.photos.enabled ? .running : .idle
    photosTaskMessage = "Stopped"
    Task {
      await refreshPhotosMetricsOnly()
      await refreshPipelineSnapshots()
    }
  }

  func runPhotosPilot() {
    guard !isRunningPhotosTask else { return }
    let album = multiConfig.photos.pilotAlbumName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !album.isEmpty else {
      lastError = "Set a Pilot Album Name first in Photos -> Archive."
      return
    }
    isRunningPhotosTask = true
    isPhotosPaused = false
    photosPipelineState = .syncing
    photosErrorMessage = nil
    photosTaskMessage = "Running Pilot on album '\(album)'…"
    lastError = nil

    photosTask = Task {
      defer {
        isRunningPhotosTask = false
        photosTask = nil
      }
      await refreshPipelineSnapshots()
      guard let pipe = await rebuildPhotosPipelineIfConfigured() else {
        lastError = "Configure and select a Primary Destination first."
        photosErrorMessage = lastError
        photosPipelineState = .idle
        await refreshPipelineSnapshots()
        return
      }
      do {
        let report = try await pipe.runPilot(albumName: album)
        lastPilotReport = report
        photosTaskMessage =
          "Pilot done: scanned=\(report.scannedAssets), "
          + "created=\(report.revisionsCreated), skipped=\(report.skippedIdentical), "
          + "pending=\(report.pendingAssets), conflicts=\(report.conflictAssets)"
        lastReconciliationReport = try await pipe.generateReconciliationReport(
          writeReportFile: false)
        let snap = await pipe.healthSnapshot()
        photosPipelineState = snap.state
        await refreshPhotosMetricsOnly()
        await refreshPipelineSnapshots()
      } catch is CancellationError {
        photosPipelineState = isPhotosPaused ? .paused : .idle
        photosTaskMessage = isPhotosPaused ? "Pilot paused." : "Pilot stopped."
        await refreshPipelineSnapshots()
      } catch {
        lastError = error.localizedDescription
        photosErrorMessage = error.localizedDescription
        let snap = await pipe.healthSnapshot()
        photosPipelineState = snap.state
        photosTaskMessage = "Pilot failed: \(error.localizedDescription)"
        await refreshPipelineSnapshots()
      }
    }
  }

  func runPhotosReconcile() {
    guard !isRunningPhotosTask else { return }
    isRunningPhotosTask = true
    photosPipelineState = .syncing
    photosErrorMessage = nil
    photosTaskMessage = "Reconciling Photos inventory & off-NAS status…"
    lastError = nil

    photosTask = Task {
      defer {
        isRunningPhotosTask = false
        photosTask = nil
      }
      await refreshPipelineSnapshots()
      guard let pipe = await rebuildPhotosPipelineIfConfigured() else {
        lastError = "Configure and select a Primary Destination first."
        photosErrorMessage = lastError
        photosPipelineState = .idle
        return
      }
      do {
        _ = try await pipe.captureBaselineInventory()
        let report = try await pipe.generateReconciliationReport(writeReportFile: true)
        lastReconciliationReport = report
        offNASStatus = report.lastOffNASBackup
        photosTaskMessage =
          "Reconciled \(report.counts.totalBaseline) assets "
          + "(\(report.counts.verifiedCount) verified, "
          + "\(report.counts.pendingCount + report.counts.discoveredCount) pending, "
          + "\(report.counts.excludedCount) excluded)"
        let snap = await pipe.healthSnapshot()
        photosPipelineState = snap.state == .syncing ? .running : snap.state
        await refreshPhotosMetricsOnly()
        await refreshPipelineSnapshots()
      } catch is CancellationError {
        photosPipelineState = isPhotosPaused ? .paused : .idle
        photosTaskMessage = "Reconciliation stopped."
        await refreshPipelineSnapshots()
      } catch {
        lastError = error.localizedDescription
        photosErrorMessage = error.localizedDescription
        photosPipelineState = .error
        photosTaskMessage = "Reconciliation failed: \(error.localizedDescription)"
        await refreshPipelineSnapshots()
      }
    }
  }

  func runRestoreVerification() {
    let snapPath = restoreSnapshotPathInput.trimmingCharacters(in: .whitespacesAndNewlines)
    let copyPath = restoreIndependentCopyPathInput.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !snapPath.isEmpty || !copyPath.isEmpty else {
      lastError = "Enter a Snapshot path and/or Independent Copy path to verify restore."
      return
    }
    isRunningPhotosTask = true
    photosTaskMessage = "Verifying restore samples…"
    lastError = nil

    Task {
      defer { isRunningPhotosTask = false }
      do {
        let verifier = RestoreVerifier()
        var snapReport: RestoreVerificationReport?
        var copyReport: RestoreVerificationReport?
        if !snapPath.isEmpty {
          snapReport = try await verifier.verifyFilesystemSample(
            from: URL(fileURLWithPath: snapPath, isDirectory: true),
            label: "Snapshot",
            sampleCount: restoreSampleCount
          )
        }
        if !copyPath.isEmpty {
          copyReport = try await verifier.verifyFilesystemSample(
            from: URL(fileURLWithPath: copyPath, isDirectory: true),
            label: "Independent Copy",
            sampleCount: restoreSampleCount
          )
        }
        let dual = DualRestoreVerificationReport(
          snapshotReport: snapReport, independentCopyReport: copyReport)
        lastRestoreReport = dual
        photosTaskMessage =
          dual.allPassed
          ? "Restore verification PASSED across sampled files."
          : "Restore verification reported failures — inspect Details."
      } catch {
        lastError = error.localizedDescription
        photosTaskMessage = "Restore verify error: \(error.localizedDescription)"
      }
    }
  }

  func runImmichTwoWaySync(from id: String? = nil) {
    guard !isRunningPhotosTask else { return }
    guard let selected = id ?? multiConfig.primaryID(for: .photos),
      let primaryCfg = multiConfig.activeImport(from: selected),
      primaryCfg.kind == .immich,
      let immichDest = try? makeDestination(from: primaryCfg) as? ImmichDestination
    else {
      lastError = "Choose an enabled Immich import and allow it to write to Apple Photos."
      return
    }
    let options = ImmichTwoWaySyncOptions(
      from: primaryCfg,
      preferredLibrary: multiConfig.routePolicy.preferredLibrary(for: primaryCfg.id))
    guard options.anyEnabled else {
      lastError =
        "Enable at least one opt-in Two-Way Sync toggle under the Immich destination settings."
      return
    }

    isRunningPhotosTask = true
    photosPipelineState = .syncing
    photosErrorMessage = nil
    photosTaskMessage = "Running Immich <-> Apple Photos two-way sync…"
    lastError = nil

    photosTask = Task {
      defer {
        isRunningPhotosTask = false
        photosTask = nil
      }
      do {
        #if os(macOS)
          let enricher = LivePhotosSQLiteEnricher(
            databasePath: multiConfig.photos.resolvedPhotosDatabasePath)
          let library = LivePhotosLibraryProvider(metadataEnricher: enricher)
          let writer = LivePhotosLibraryWriter()
        #else
          let library = MockPhotosLibraryProvider()
          let writer = MockPhotosLibraryProvider()
        #endif
        let inv = try PhotosInventoryStore()
        let staging = StagingManager(
          minFreeBytes: Int64(multiConfig.photos.stagingMinFreeGB * 1_073_741_824),
          maxUsageBytes: Int64(multiConfig.photos.stagingMaxUsageGB * 1_073_741_824)
        )
        #if os(macOS)
          let engine = ImmichTwoWaySyncEngine(
            destination: immichDest,
            library: library,
            writer: writer,
            inventoryStore: inv,
            stagingManager: staging,
            options: options
          )
          let rep = try await engine.runSync()
          lastTwoWaySyncReport = rep
          photosPipelineState =
            photosBackupPaused ? .paused : (multiConfig.photos.enabled ? .running : .idle)
          photosTaskMessage =
            "2-way sync complete: imported=\(rep.importedAssets), "
            + "favorites=\(rep.favoritesSyncedToApple), "
            + "dates/GPS=\(rep.datesOrLocationsSyncedToApple), "
            + "albums=\(rep.albumsSyncedToApple)"
          await refreshPhotosMetricsOnly()
          await refreshPipelineSnapshots()
        #endif
      } catch is CancellationError {
        photosPipelineState = isPhotosPaused ? .paused : .idle
        photosTaskMessage = "Two-way sync stopped."
        await refreshPipelineSnapshots()
      } catch {
        lastError = error.localizedDescription
        photosErrorMessage = error.localizedDescription
        photosPipelineState = .error
        photosTaskMessage = "Two-way sync error: \(error.localizedDescription)"
        await refreshPipelineSnapshots()
      }
    }
  }

  func refreshPhotosMetricsOnly() async {
    if let inv = try? PhotosInventoryStore(), let counts = try? inv.countsSummary() {
      photosCounts = counts
    }
    let sources: [(PipelineKind, ArchiveSource)] = [
      (.voiceMemos, .voiceMemos), (.appleNotes, .notes), (.contactsSnapshot, .contacts),
    ]
    var map: [PipelineKind: Int] = [:]
    for (kind, source) in sources {
      guard let id = multiConfig.primaryID(for: source),
        let inventory = try? SourcesInventoryStore(destinationID: id)
      else { continue }
      map[kind] = try? inventory.items(sourceKind: kind).filter { $0.status == .verified }.count
    }
    additionalSourcesVerifiedCounts = map
    if let primary = selectedPrimaryDestinationConfig() {
      let resolvedRoot: URL?
      if let fsDest = try? makeDestination(from: primary) as? AtomicFilesystemDestination {
        if let active = await NetworkMountManager.shared.activeResolution(for: primary.id) {
          resolvedRoot = active.archiveRootURL
        } else if !primary.rootPath.isEmpty {
          resolvedRoot = fsDest.currentArchiveRootURL()
        } else {
          resolvedRoot = nil
        }
      } else {
        resolvedRoot = nil
      }
      if let resolvedRoot {
        offNASStatus = offNASMonitor.evaluate(
          archiveRootURL: resolvedRoot,
          markerRelativePath: primary.offNASStatusRelativePath,
          maxStaleHours: multiConfig.photos.offNASMaxStaleHours
        )
      }
    }
  }
}
