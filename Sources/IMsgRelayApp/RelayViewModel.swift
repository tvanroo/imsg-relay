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

struct RelayCardSnapshot: Identifiable {
  let id: String
  let title: String
  let systemImage: String
  let tint: Color
  let destinationSummary: String
  let state: PipelineState
  let activeOperation: String?
  let progressFraction: Double?
  let progressSummary: String
  let throughputSummary: String?
  let errorMessage: String?
  let isPaused: Bool
  let isBusy: Bool
  let editSection: RelayEditor
}

@MainActor
final class RelayViewModel: ObservableObject {
  // The original account retains its existing config, tokens, and backfill database.
  @Published var googleDestinations: [GoogleDestination] = []
  @Published var googleStatuses: [UUID: String] = [:]
  @Published var googleConnected: Set<UUID> = []
  @Published var googleBusy = false
  @Published var googleError: String?
  @Published var googleServices: [UUID: RelayService] = [:]
  var googleGenerations: [UUID: UUID] = [:]
  var googleStoreAvailable = false
  var googleStopping = false
  @Published var changingGoogleSwitch = false
  @Published var startingPrimary = false
  var primarySourceWait = PrimarySourceWait()
  private(set) var configReadable = true
  private(set) var multiConfigReadable = true
  let primaryPauseKey = "MacRelayPrimaryGooglePaused"
  var primaryGeneration = UUID()
  // MARK: - Primary Messages -> Gmail State
  @Published var config: RelayConfig
  @Published var clientSecretInput: String = ""
  @Published var hasStoredClientSecret: Bool = false
  @Published var isSignedIn: Bool = false
  @Published var isRelayRunning: Bool = false
  @Published var isPaused: Bool = false
  @Published var isAuthenticating: Bool = false
  @Published var isSyncingContacts: Bool = false
  @Published var isBackfilling: Bool = false
  @Published var statusMessage: String = "Idle"
  @Published var lastError: String? = nil
  @Published var stats: RelayStatsSnapshot? = nil
  @Published var activityLog: [RelayActivityEvent] = []
  @Published var recentChats: [Chat] = []
  @Published var contactSyncPreview: ContactSyncReport? = nil
  @Published var backfillSinceDate: Date =
    Calendar.current.date(byAdding: .day, value: -14, to: Date()) ?? Date()
  @Published var backfillProgress: BackfillProgress? = nil
  @Published var launchAgentInstalled: Bool = false
  @Published var fullDiskAccessGranted: Bool = false
  @Published var contactsAuthorized: Bool = false
  @Published var indexedContactHandles: Int = 0
  @Published var isRunningSmokeTest: Bool = false
  @Published var smokeTestResult: String? = nil

  // MARK: - Multi-Relay State (Photos, Destinations, Additional Sources)
  @Published var multiConfig: MultiRelayConfig
  var savedAssistantLibrary: AssistantLibraryState?
  @Published var migrationReport: LegacyMigrationReport? = nil
  @Published var pipelineSnapshots: [PipelineHealthSnapshot] = []
  @Published var unifiedEvents: [PipelineEvent] = []
  @Published var photosAuthorization: PhotosAuthorizationState = .notDetermined
  @Published var photosCounts: PhotosInventoryCounts? = nil
  @Published var lastPilotReport: PilotRunReport? = nil
  @Published var lastReconciliationReport: ReconciliationReport? = nil
  @Published var lastRestoreReport: DualRestoreVerificationReport? = nil
  @Published var lastTwoWaySyncReport: TwoWaySyncReport? = nil
  @Published var offNASStatus: OffNASBackupStatus? = nil
  @Published var isRunningPhotosTask: Bool = false
  @Published var photosTaskMessage: String = ""
  @Published var photosProgress: PhotosProgressUpdate? = nil
  @Published var photosPipelineState: PipelineState = .idle
  @Published var isPhotosPaused = UserDefaults.standard.bool(forKey: "photosBackfillUserPaused")
  @Published private(set) var isRunningPhotosBackup = false
  @Published private(set) var photosBackupFailure: String?
  @Published private(set) var photosRecoveryRequired = false

  var photosBackupPaused: Bool {
    isPhotosPaused || photosRecoveryRequired || photosPipelineState == .paused
      || UserDefaults.standard.bool(forKey: "photosBackfillUserPaused")
  }

  var photosPauseReason: String {
    if photosRecoveryRequired {
      return PhotosBackfillError.recoveryRequired.localizedDescription
    }
    return "Backup paused. Resume to catch up on changes since the last backup."
  }

  @Published var photosErrorMessage: String? = nil
  @Published var restoreSnapshotPathInput: String = ""
  @Published var restoreIndependentCopyPathInput: String = ""
  @Published var restoreSampleCount: Int = 5
  @Published var destinationHealthResults: [String: String] = [:]
  @Published var isRunningAdditionalSources: Bool = false
  @Published var additionalSourcesResult: String? = nil
  @Published var additionalSourcesVerifiedCounts: [PipelineKind: Int] = [:]
  @Published var localNetworkStatus: LocalNetworkPermissionState = .unknown
  @Published var lastHealthCheckAt: Date? = nil
  @Published var isBootstrappingPermissions: Bool = false

  let configStore = RelayConfigStore()
  let multiConfigStore = MultiRelayConfigStore()
  let oauth = GoogleOAuthClient()
  let launchAgent = LaunchAgentManager()
  let contactsDirectory = AppleContactsDirectory()
  let offNASMonitor = OffNASBackupMonitor()
  private(set) var supervisor: PipelineSupervisor?
  var relayService: RelayService?
  var messagesPipeline: MessagesGmailPipeline?
  private(set) var photosPipeline: PhotosRelayPipeline?
  private var photosObserverToken = UUID()
  var watchedPipeline: PhotosRelayPipeline?
  private var pipelineRefreshToken = UUID()
  private(set) var livePhotoTransfers = 0
  var inventoryUpgrade: Task<Void, Error>?
  var pendingInventoryBinding: MultiRelayConfig?
  @Published var photosDeferred = PhotosDeferredWork.load() {
    didSet { if oldValue != photosDeferred { photosDeferred.save() } }
  }
  var checkingDeferredPhotos = false
  var observedPhotoAccess: Bool?
  var photosThrottleWait = PhotosThrottleWait()
  private(set) var photosObserver: PhotosLiveObserver?
  var backfillTask: Task<Void, Never>?
  var photosTask: Task<Void, Never>?
  var healthMonitorTask: Task<Void, Never>?
  var workspaceObservers: [NSObjectProtocol] = []
  var sigtermSource: DispatchSourceSignal?

  init() {
    self.migrationReport = try? multiConfigStore.migrateFromLegacyIfNeeded()
    do { self.config = try configStore.load() } catch {
      self.config = RelayConfig()
      self.configReadable = false
    }
    do {
      self.multiConfig = try multiConfigStore.load()
      guard !multiConfig.hasAmbiguousStorageIDs else {
        throw DestinationError.invalidConfiguration("Check duplicate storage identifiers.")
      }
      multiConfig.pinAssistantLibrary()
      savedAssistantLibrary = multiConfig.assistantLibraryState
      pendingInventoryBinding = multiConfig
      do {
        try prepareInventoryUpgrade()
      } catch {
        lastError = "Check access to the Mac backup inventory before editing storage."
      }
    } catch {
      self.multiConfig = MultiRelayConfig(messagesGmailEnabled: false)
      self.multiConfigReadable = false
    }
    if !configReadable || !multiConfigReadable {
      lastError =
        "Could not read settings. Affected relays are off. Restore the settings file and reopen Mac Relay."
    }
    self.isPaused = UserDefaults.standard.bool(forKey: primaryPauseKey)
    self.launchAgentInstalled = launchAgent.isInstalled()

    let sup = PipelineSupervisor { [weak self] event in
      Task { @MainActor in
        self?.appendUnifiedEvent(event)
      }
    }
    self.supervisor = sup

    setupLifecycleObservers()
    Task {
      await recheckPermissions()
      await loadRecentChats()
      await setupSupervisedPipelines()
      await loadAdditionalAccounts()
      if isSignedIn {
        await startRelayIfPossible()
        await checkAndResumeBackfillIfNeeded()
      }
      await refreshPipelineSnapshots()
      startPersistentHealthMonitor()
      VoicemailTranscriptionController.shared.start()
      VoicemailGmailController.shared.start(vm: self)
    }
  }
}

extension RelayViewModel {
  func startPhotosObserverIfAuthorized(pipeline: PhotosRelayPipeline) {
    #if os(macOS)
      guard photosAuthorization.canReadAssets, multiConfig.photos.enabled,
        multiConfig.photos.liveWatchEnabled
      else { return }
      photosObserver?.stopObserving()
      let token = UUID()
      photosObserverToken = token
      watchedPipeline = pipeline
      let obs = PhotosLiveObserver { [weak self] changedIDs in
        Task { @MainActor in
          guard let self, self.photosObserverToken == token, self.photosObserver != nil,
            self.multiConfigReadable, !self.photosBackupPaused, self.multiConfig.photos.enabled,
            self.multiConfig.photos.liveWatchEnabled, !self.photoRouteIDs.isEmpty
          else { return }
          guard !self.isRunningPhotosTask, self.livePhotoTransfers == 0,
            self.waitingPhotoStorage.isEmpty,
            self.photosAuthorization.canReadAssets,
            SystemPowerMonitor.activePauseState(for: self.multiConfig.throttle) == nil
          else {
            self.deferWatchedPhotos()
            return
          }
          self.livePhotoTransfers += 1
          defer { self.livePhotoTransfers -= 1 }
          if let failure = await self.deliverWatchedPhotos(changedIDs, pipeline: pipeline) {
            self.photosBackupFailure = failure
            self.photosTaskMessage = "Check Photos access and your storage, then retry the backup."
          }
          await self.refreshPhotosMetricsOnly()
        }
      }
      obs.startObserving()
      photosObserver = obs
    #endif
  }

  func refreshSavedPipelines(catchUpPhotos: Set<String> = []) {
    photosObserver?.stopObserving()
    photosObserver = nil
    watchedPipeline = nil
    photosObserverToken = UUID()
    let refresh = UUID()
    pipelineRefreshToken = refresh
    photosDeferred.prune(using: multiConfig)
    photosDeferred.deferLive(catchUpPhotos)
    Task {
      guard pipelineRefreshToken == refresh else { return }
      if isRunningPhotosTask, let activePipe = photosPipeline {
        await activePipe.updateConfig(multiConfig.photos)
        await activePipe.updateThrottleConfig(multiConfig.throttle)
      } else {
        _ = await rebuildPhotosPipelineIfConfigured()
      }
      guard pipelineRefreshToken == refresh else { return }
      if let pipe = photosPipeline, multiConfig.photos.enabled, multiConfig.photos.liveWatchEnabled
      {
        startPhotosObserverIfAuthorized(pipeline: pipe)
      }
      await resumeDeferredPhotosIfNeeded()
      await refreshPhotosMetricsOnly()
      await refreshPipelineSnapshots()
    }
  }

  // MARK: - Photos & Multi-Destination Actions

  func rebuildPhotosPipelineIfConfigured(only scope: Set<String>? = nil) async
    -> PhotosRelayPipeline?
  {
    var available: [(DestinationConfig, any ArchiveDestination)] = []
    var unavailable: [String] = []
    for config in multiConfig.activeDestinations(for: .photos) {
      guard scope?.contains(config.id) != false else { continue }
      do {
        available.append((config, try makeDestination(from: config)))
      } catch {
        unavailable.append(config.name)
        destinationHealthResults[config.id] = "Check settings: " + error.localizedDescription
      }
    }
    if !unavailable.isEmpty {
      photosBackupFailure =
        "Check storage settings for " + unavailable.joined(separator: ", ") + ". Retry to catch up."
    }
    guard let (primaryCfg, primary) = available.first else {
      if let id = photosPipeline?.id {
        photosPipeline = nil
        await supervisor?.unregister(id: id)
      }
      return nil
    }
    do {
      let secondaries = available.dropFirst().map { $0.1 }
      let inv = try PhotosInventoryStore()
      let journal = try PublicationJournal()
      let staging = StagingManager(
        minFreeBytes: Int64(multiConfig.photos.stagingMinFreeGB * 1_073_741_824),
        maxUsageBytes: Int64(multiConfig.photos.stagingMaxUsageGB * 1_073_741_824)
      )
      #if os(macOS)
        let enricher = LivePhotosSQLiteEnricher(
          databasePath: multiConfig.photos.resolvedPhotosDatabasePath)
        let library = LivePhotosLibraryProvider(metadataEnricher: enricher)
      #else
        let library = MockPhotosLibraryProvider()
      #endif
      let pipe = PhotosRelayPipeline(
        library: library,
        inventoryStore: inv,
        journal: journal,
        stagingManager: staging,
        primaryDestination: primary,
        secondaryDestinations: secondaries,
        config: multiConfig.photos,
        throttleConfig: multiConfig.throttle,
        offNASMarkerRootURL: primaryCfg.rootPath.isEmpty
          ? nil : URL(fileURLWithPath: primaryCfg.rootPath, isDirectory: true),
        onEvent: { [weak self] event in
          Task { @MainActor in
            self?.appendUnifiedEvent(event)
          }
        },
        onProgress: { [weak self] update in
          Task { @MainActor in
            self?.applyPhotosProgress(update)
          }
        }
      )
      photosPipeline = pipe
      await supervisor?.register(pipe)
      if !isRunningPhotosTask {
        let snap = await pipe.healthSnapshot()
        photosPipelineState = photosThrottleWait.reason ?? snap.state
        photosErrorMessage = snap.errorMessage
      }
      return pipe
    } catch {
      appendUnifiedEvent(
        PipelineEvent(
          pipelineID: "photos_archive", level: .error,
          summary: "Photos pipeline setup error: \(error.localizedDescription)"))
      if let id = photosPipeline?.id {
        photosPipeline = nil
        await supervisor?.unregister(id: id)
      }
      return nil
    }
  }

  private func applyPhotosProgress(_ update: PhotosProgressUpdate) {
    guard !photosRecoveryRequired, !UserDefaults.standard.bool(forKey: "photosBackfillUserPaused")
    else { return }
    photosProgress = update
    photosPipelineState = update.state
    photosTaskMessage = update.phase
    if update.state == .paused {
      isPhotosPaused = true
    } else if update.state == .syncing || update.state == .running {
      isPhotosPaused = false
    }
    let existing = photosCounts
    photosCounts = PhotosInventoryCounts(
      totalBaseline: max(existing?.totalBaseline ?? 0, update.totalBaseline),
      discoveredCount: 0,
      pendingCount: update.pendingCount,
      verifiedCount: update.verifiedCount,
      excludedCount: existing?.excludedCount ?? 0,
      conflictCount: existing?.conflictCount ?? 0,
      sourceDeletedRetainedCount: existing?.sourceDeletedRetainedCount ?? 0,
      lastVerifiedDeliveryAt: existing?.lastVerifiedDeliveryAt
    )
    Task {
      await refreshPipelineSnapshots()
    }
  }

  func runPhotosBackfill(
    start: PhotosBackfillStart = .userInitiated, only scope: Set<String>? = nil
  ) {
    let targets = scope.map { photoRouteIDs.intersection($0) } ?? photoRouteIDs
    guard multiConfigReadable, !isRunningPhotosTask, livePhotoTransfers == 0, !targets.isEmpty,
      start == .userInitiated || !photosBackupPaused
    else { return }
    isRunningPhotosTask = true
    isRunningPhotosBackup = true
    photosThrottleWait = PhotosThrottleWait()
    photosDeferred.begin(targets)
    photosRecoveryRequired = false
    photosBackupFailure = nil
    photosProgress = nil
    isPhotosPaused = false
    UserDefaults.standard.set(false, forKey: "photosBackfillUserPaused")
    UserDefaults.standard.set(true, forKey: "photosBackfillShouldResume")
    photosPipelineState = .syncing
    photosErrorMessage = nil
    photosTaskMessage = "Scanning Apple Photos library & running backfill…"

    photosTask = Task {
      defer {
        isRunningPhotosBackup = false
        isRunningPhotosTask = false
        photosTask = nil
      }
      await refreshPipelineSnapshots()
      guard let pipe = await rebuildPhotosPipelineIfConfigured(only: targets) else {
        photosBackupFailure = "Check that your primary storage is set up and available."
        photosTaskMessage = "Couldn’t open the archive."
        photosPipelineState = .idle
        await refreshPipelineSnapshots()
        return
      }
      do {
        try Task.checkCancellation()
        if targets == photoRouteIDs, watchedPipeline !== pipe, multiConfig.photos.liveWatchEnabled {
          startPhotosObserverIfAuthorized(pipeline: pipe)
        }
        await pipe.setUserPaused(false)
        let report = try await pipe.runBoundedBackfill(
          batchSize: multiConfig.photos.batchSize, start: start)
        lastPilotReport = report
        lastReconciliationReport = try await pipe.generateReconciliationReport(
          writeReportFile: true)
        let snap = await pipe.healthSnapshot()
        let offline = await pipe.takeUnavailableStorage()
        try Task.checkCancellation()
        photosThrottleWait = PhotosThrottleWait(afterBackfill: snap.state)
        photosPipelineState = snap.state
        if snap.state == .pausedPower || snap.state == .pausedSchedule || snap.state == .paused {
          photosTaskMessage =
            "\(snap.state.displayLabel): created=\(report.revisionsCreated), remaining pending will auto-resume."
        } else {
          photosDeferred.finish(
            unavailable: report.pendingAssets > 0 || report.secondaryDeliveriesFailed > 0
              ? offline : [])
          if report.secondaryDeliveriesFailed > 0 && offline.isEmpty {
            photosBackupFailure =
              "An additional copy failed. Retry to catch up without repeating completed copies."
          } else if report.conflictAssets > 0 {
            photosBackupFailure = "Check the conflicting copies before retrying."
          } else if report.pendingAssets > 0, offline.isEmpty, let failure = snap.errorMessage {
            photosBackupFailure = failure
          } else if report.pendingAssets == 0, photosBackupFailure == nil {
            UserDefaults.standard.set(false, forKey: "photosBackfillShouldResume")
          }
          photosTaskMessage =
            "Backfill finished: created=\(report.revisionsCreated), skipped=\(report.skippedIdentical), pending=\(report.pendingAssets)"
        }
        await refreshPhotosMetricsOnly()
        await refreshPipelineSnapshots()
      } catch PhotosBackfillError.recoveryRequired {
        photosRecoveryRequired = true
        isPhotosPaused = true
        photosPipelineState = .paused
        photosTaskMessage = photosPauseReason
        photosProgress = nil
        appendEvent(.warning, photosPauseReason)
        await refreshPhotosMetricsOnly()
        await refreshPipelineSnapshots()
      } catch is CancellationError {
        photosPipelineState = isPhotosPaused ? .paused : .idle
        photosTaskMessage =
          isPhotosPaused ? "Paused cleanly (checkpoint saved)." : "Backfill stopped."
        await refreshPhotosMetricsOnly()
        await refreshPipelineSnapshots()
      } catch {
        let offline = await pipe.takeUnavailableStorage()
        guard !Task.isCancelled, !photosBackupPaused else { return }
        if !offline.isEmpty { photosDeferred.finish(unavailable: offline) }
        photosBackupFailure = offline.isEmpty ? error.localizedDescription : nil
        photosProgress = nil
        photosPipelineState = offline.isEmpty ? .error : .destinationOffline
        photosTaskMessage =
          offline.isEmpty
          ? "Check Photos access and your archive connection, then retry the backup."
          : "Reconnect your storage. Backup will resume automatically."
        appendEvent(.warning, photosTaskMessage)
        await refreshPhotosMetricsOnly()
        await refreshPipelineSnapshots()
      }
    }
  }
}
