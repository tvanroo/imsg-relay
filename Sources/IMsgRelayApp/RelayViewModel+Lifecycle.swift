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

/// Only a cleanly interrupted backfill arms this wait. Pilot reads, status
/// refreshes and new settings cannot create an intention to start a backup.
struct PhotosThrottleWait {
  let reason: PipelineState?

  init(afterBackfill state: PipelineState = .idle) {
    reason = state == .pausedPower || state == .pausedSchedule ? state : nil
  }

  func canResume(
    saved: Bool, paused: Bool, busy: Bool, authorized: Bool, config: MultiRelayConfig,
    activeLimit: @autoclosure () -> PipelineState?
  ) -> Bool {
    reason != nil && saved && !paused && !busy && authorized
      && !config.activeDestinations(for: .photos).isEmpty && activeLimit() == nil
  }
}

extension RelayViewModel {
  private func resumeThrottledPhotosIfNeeded() {
    guard !Task.isCancelled, healthMonitorTask != nil, multiConfigReadable,
      photosThrottleWait.canResume(
        saved: UserDefaults.standard.bool(forKey: "photosBackfillShouldResume"),
        paused: photosBackupPaused, busy: isRunningPhotosTask || livePhotoTransfers > 0,
        authorized: photosAuthorization.canReadAssets, config: multiConfig,
        activeLimit: SystemPowerMonitor.activePauseState(for: multiConfig.throttle))
    else { return }
    runPhotosBackfill(start: .automatic)
  }

  func setupLifecycleObservers() {
    #if os(macOS)
      let wsCenter = NSWorkspace.shared.notificationCenter
      let sleepObs = wsCenter.addObserver(
        forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
      ) { [weak self] _ in
        Task { @MainActor in
          await self?.handleWillSleep()
        }
      }
      let wakeObs = wsCenter.addObserver(
        forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
      ) { [weak self] _ in
        Task { @MainActor in
          await self?.handleDidWake()
        }
      }
      let termObs = NotificationCenter.default.addObserver(
        forName: NSApplication.willTerminateNotification, object: nil, queue: .main
      ) { [weak self] _ in
        Task { @MainActor in
          self?.markCleanShutdownSync()
        }
      }
      let activeObs = NotificationCenter.default.addObserver(
        forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
      ) { [weak self] _ in
        Task { @MainActor in
          await self?.runPersistentHealthTick()
        }
      }
      workspaceObservers = [sleepObs, wakeObs, termObs, activeObs]

      signal(SIGTERM, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
      source.setEventHandler { [weak self] in
        Task { @MainActor in
          self?.markCleanShutdownSync()
          await self?.stopAllPipelines()
          NSApplication.shared.terminate(nil)
        }
      }
      source.resume()
      sigtermSource = source
    #endif
  }

  func markCleanShutdownSync() {
    if let rStore = try? RelayStore() {
      try? rStore.markActiveBackfillCleanlyInterrupted()
    }
    if isRunningPhotosBackup && !photosRecoveryRequired,
      let store = try? PhotosInventoryStore(),
      let checkpoint = try? store.loadBackfillCheckpoint(), checkpoint.shouldAutoResume
    {
      try? store.markBackfillInterruptedCleanly()
    }
  }

  private func handleWillSleep() async {
    markCleanShutdownSync()
    for service in googleServices.values { await service.flushAllBatches() }
    if let service = relayService {
      await service.flushAllBatches()
    }
    if let supervisor {
      await supervisor.handleSystemSleep()
    }
    appendEvent(.info, "System going to sleep — flushed pending batches & saved checkpoints")
  }

  private func handleDidWake() async {
    for service in googleServices.values { await service.handleSystemWake() }
    if let service = relayService {
      await service.handleSystemWake()
    } else if isSignedIn {
      await startRelayIfPossible()
    }
    if let supervisor {
      await supervisor.handleSystemWake()
    }
    if !isBackfilling {
      await checkAndResumeBackfillIfNeeded()
    }
    resumeThrottledPhotosIfNeeded()
    await refreshPipelineSnapshots()
  }

  func checkAndResumeBackfillIfNeeded() async {
    guard !isPaused, multiConfig.messagesGmailEnabled, isSignedIn, !isBackfilling else { return }
    guard let rStore = try? RelayStore(),
      let job = try? rStore.activeBackfillJob()
    else { return }

    if job.shouldAutoResume {
      backfillSinceDate = job.sinceDate
      let df = DateFormatter()
      df.dateStyle = .medium
      appendEvent(.info, "Resuming interrupted backfill since \(df.string(from: job.sinceDate))...")
      runBackfill(sinceOverride: job.sinceDate)
    } else {
      try? rStore.clearActiveBackfillJob()
      let msg =
        "Previous backfill crashed repeatedly — auto-resume paused to prevent a crash loop. Click Run Backfill to retry manually."
      lastError = msg
      appendEvent(.warning, msg)
    }
  }

  func setupSupervisedPipelines() async {
    guard let supervisor else { return }
    if let pipe = await rebuildPhotosPipelineIfConfigured() {
      await supervisor.register(pipe)
      if multiConfig.photos.enabled && multiConfig.photos.liveWatchEnabled {
        startPhotosObserverIfAuthorized(pipeline: pipe)
      }
      await checkAndResumePhotosBackfillIfNeeded()
    }
  }

  private func checkAndResumePhotosBackfillIfNeeded() async {
    guard multiConfig.photos.enabled,
      photosAuthorization.canReadAssets,
      !isRunningPhotosTask,
      !UserDefaults.standard.bool(forKey: "photosBackfillUserPaused")
    else { return }
    let hasCheckpoint = (try? PhotosInventoryStore().loadBackfillCheckpoint()) != nil
    let shouldResume = UserDefaults.standard.bool(forKey: "photosBackfillShouldResume")
    let counts = try? PhotosInventoryStore().countsSummary()
    let hasPending = (counts?.pendingCount ?? 0) + (counts?.discoveredCount ?? 0) > 0
    let needsBaseline = (counts?.totalBaseline ?? 0) == 0
    if hasCheckpoint || shouldResume || hasPending || needsBaseline {
      appendEvent(.info, "Auto-resuming Photos baseline/backfill after launch.")
      runPhotosBackfill(start: .automatic)
    }
  }

  func stopAllPipelines() async {
    googleStopping = true
    await stopAdditionalAccounts()
    healthMonitorTask?.cancel()
    healthMonitorTask = nil
    photosObserver?.stopObserving()
    await stopRelay()
    if let supervisor {
      await supervisor.stopAll()
    }
  }

  func startPersistentHealthMonitor() {
    healthMonitorTask?.cancel()
    healthMonitorTask = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 30_000_000_000)
        guard !Task.isCancelled, let self else { return }
        await self.runPersistentHealthTick()
      }
    }
  }

  func runPersistentHealthTick() async {
    let prevFDA = fullDiskAccessGranted
    let prevContacts = contactsAuthorized
    let prevPhotos = photosAuthorization

    await refreshStatus()
    if multiConfig.messagesGmailEnabled, fullDiskAccessGranted,
      googleDestinations.contains(where: { $0.isEnabled && googleServices[$0.id] == nil })
    {
      await refreshAdditionalAccounts()
    }
    lastHealthCheckAt = Date()

    if !prevFDA && fullDiskAccessGranted {
      appendUnifiedEvent(
        PipelineEvent(
          pipelineID: "permissions", level: .info,
          summary: "Full Disk Access detected — resuming protected pipelines"))
      if isSignedIn && !isRelayRunning {
        await startRelayIfPossible()
      }
    }
    if !prevContacts && contactsAuthorized {
      appendUnifiedEvent(
        PipelineEvent(
          pipelineID: "permissions", level: .info,
          summary: "Apple Contacts access detected (\(indexedContactHandles) handles indexed)"))
    }
    if !prevPhotos.canReadAssets && photosAuthorization.canReadAssets {
      lastError = nil
      appendUnifiedEvent(
        PipelineEvent(
          pipelineID: "photos_archive", level: .info,
          summary: "Apple Photos access granted — initializing Photos pipeline & observer"))
      if !isRunningPhotosTask, !photosBackupPaused,
        let pipe = await rebuildPhotosPipelineIfConfigured()
      {
        await supervisor?.register(pipe)
        await supervisor?.startPipeline(id: pipe.id)
        if multiConfig.photos.enabled && multiConfig.photos.liveWatchEnabled {
          startPhotosObserverIfAuthorized(pipeline: pipe)
          runPhotosBackfill(start: .automatic)
        }
      }
    }

    resumeThrottledPhotosIfNeeded()

    // Proactively verify/failover primary network share mount if configured
    if let primaryCfg = selectedPrimaryDestinationConfig(), !primaryCfg.shareEndpoints.isEmpty,
      let dest = try? makeDestination(from: primaryCfg)
    {
      if let health = try? await dest.checkHealth() {
        destinationHealthResults[primaryCfg.id] = "OK: \(health.detail)"
      }
    }
    await refreshPipelineSnapshots()
  }

  func refreshPipelineSnapshots() async {
    guard let supervisor else { return }
    pipelineSnapshots = await supervisor.healthSnapshots()
  }

  func appendEvent(_ level: RelayActivityEvent.Level, _ summary: String) {
    activityLog.insert(RelayActivityEvent(level: level, summary: summary), at: 0)
    if activityLog.count > 200 {
      activityLog.removeLast(activityLog.count - 200)
    }
    let mapped: PipelineEvent.Level
    switch level {
    case .info: mapped = .info
    case .relayed: mapped = .relayed
    case .skipped: mapped = .skipped
    case .warning: mapped = .warning
    case .error: mapped = .error
    }
    appendUnifiedEvent(PipelineEvent(pipelineID: "messages_gmail", level: mapped, summary: summary))
  }

  func appendUnifiedEvent(_ event: PipelineEvent) {
    unifiedEvents.insert(event, at: 0)
    if unifiedEvents.count > 300 {
      unifiedEvents.removeLast(unifiedEvents.count - 300)
    }
  }
}
