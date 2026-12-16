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
  private var startingPrimary = false
  private var configReadable = true
  private var multiConfigReadable = true
  private let primaryPauseKey = "MacRelayPrimaryGooglePaused"
  private var primaryGeneration = UUID()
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

  private let configStore = RelayConfigStore()
  private let multiConfigStore = MultiRelayConfigStore()
  private let oauth = GoogleOAuthClient()
  private let launchAgent = LaunchAgentManager()
  let contactsDirectory = AppleContactsDirectory()
  private let offNASMonitor = OffNASBackupMonitor()
  private var supervisor: PipelineSupervisor?
  private var relayService: RelayService?
  private var messagesPipeline: MessagesGmailPipeline?
  private var photosPipeline: PhotosRelayPipeline?
  private var photosObserverToken = UUID()
  private var pipelineRefreshToken = UUID()
  private var livePhotoTransfers = 0
  private var inventoryUpgrade: Task<Void, Error>?
  private var pendingInventoryBinding: MultiRelayConfig?
  private var photoCatchUpPending = false
  private var photosObserver: PhotosLiveObserver?
  private var backfillTask: Task<Void, Never>?
  private var photosTask: Task<Void, Never>?
  private var healthMonitorTask: Task<Void, Never>?
  private var workspaceObservers: [NSObjectProtocol] = []
  private var sigtermSource: DispatchSourceSignal?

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

  // Capture the original primary IDs before saving any routing edits. If the
  // inventory is locked, allow unrelated accounts to run and retry on save.
  private func prepareInventoryUpgrade() throws {
    guard let initial = pendingInventoryBinding else { return }
    try SourcesInventoryStore.prepareLegacyMigration(config: initial)
    pendingInventoryBinding = nil
    inventoryUpgrade = Task.detached(priority: .utility) {
      try SourcesInventoryStore.migrateLegacyIfNeeded(config: initial)
    }
  }

  private func setupLifecycleObservers() {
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

  private func markCleanShutdownSync() {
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
    await refreshPipelineSnapshots()
  }

  private func checkAndResumeBackfillIfNeeded() async {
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

  private func setupSupervisedPipelines() async {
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

  private func startPhotosObserverIfAuthorized(pipeline: PhotosRelayPipeline) {
    #if os(macOS)
      guard photosAuthorization.canReadAssets, multiConfig.photos.enabled,
        multiConfig.photos.liveWatchEnabled
      else { return }
      photosObserver?.stopObserving()
      let token = UUID()
      photosObserverToken = token
      let obs = PhotosLiveObserver { [weak self] changedIDs in
        Task { @MainActor in
          guard let self, self.photosObserverToken == token, self.photosObserver != nil,
            !self.isRunningPhotosTask, !self.photosBackupPaused, self.multiConfig.photos.enabled,
            self.multiConfig.photos.liveWatchEnabled
          else { return }
          self.livePhotoTransfers += 1
          defer { self.livePhotoTransfers -= 1 }
          do {
            let report = try await pipeline.processLiveChanges(localIdentifiers: changedIDs)
            if report.secondaryDeliveriesFailed > 0 || report.conflictAssets > 0 {
              self.photosBackupFailure =
                "Check the affected copies and retry the backup to catch up."
            } else if report.pendingAssets > 0,
              let failure = await pipeline.healthSnapshot().errorMessage
            {
              self.photosBackupFailure = failure
            }
          } catch {
            self.photosBackupFailure = error.localizedDescription
          }
          await self.refreshPhotosMetricsOnly()
        }
      }
      obs.startObserving()
      photosObserver = obs
    #endif
  }

  private var primaryContactDirectory: any ContactDirectoryProviding {
    if multiConfig.routePolicy.permits(from: .contacts, to: .google("primary")) {
      return contactsDirectory
    }
    return InMemoryContactsDirectory(cards: [])
  }

  private var primaryDeliveryConfig: RelayConfig {
    config.limitedByRoutes(multiConfig, accountID: "primary")
  }

  func saveVoicemailLabel(_ label: String) -> Bool {
    var updated = config
    updated.voicemailLabel = label
    guard configReadable, updated.voicemailLabelIssue == nil else { return false }
    do {
      try configStore.save(updated)
      config = updated
      return true
    } catch {
      return false
    }
  }

  func saveConfig() {
    guard configReadable else { return }
    do {
      try configStore.save(config)
      if let relayService {
        let updated = config
        Task {
          guard self.config == updated else { return }
          await relayService.updateConfig(self.primaryDeliveryConfig)
        }
      }
      appendEvent(.info, "Messages relay settings saved")
    } catch {
      isPaused = true
      UserDefaults.standard.set(true, forKey: primaryPauseKey)
      Task { await stopRelay() }
      lastError =
        "Saving failed. The primary relay has paused. Check storage and save again before resuming."
    }
  }

  func googleRelaySwitchChanged() {
    guard multiConfigReadable else {
      multiConfig.messagesGmailEnabled = false
      lastError = "Restore the settings file and reopen Mac Relay to turn on Google accounts."
      return
    }
    do {
      try multiConfigStore.save(multiConfig)
    } catch {
      multiConfig.messagesGmailEnabled = false
      lastError =
        "Google routes stopped. Settings could not be saved. Check storage before restarting Mac Relay."
    }
    changingGoogleSwitch = true
    Task {
      defer { changingGoogleSwitch = false }
      if multiConfig.messagesGmailEnabled {
        await refreshAdditionalAccounts()
        if isSignedIn { await startRelayIfPossible() }
      } else {
        await stopAdditionalAccounts()
        await stopRelay()
      }
    }
  }

  func setAssistantLibrary(_ selection: AssistantLibrarySelection) {
    guard multiConfigReadable else { return }
    var updated = multiConfig
    updated.assistantLibrary = selection
    do {
      try multiConfigStore.save(updated)
      multiConfig = updated
    } catch {
      lastError = error.localizedDescription
    }
  }

  func saveArchiveRoutes(_ draft: MultiRelayConfig) -> Bool {
    var updated = multiConfig
    guard multiConfigReadable, !isRunningPhotosTask, livePhotoTransfers == 0,
      !isRunningAdditionalSources,
      !changingGoogleSwitch, !googleBusy, !isAuthenticating, !isSyncingContacts,
      !isRunningSmokeTest,
      updated.mergeArchiveRoutes(from: draft)
    else {
      lastError = "A connection changed or is busy. Reopen archive flows and try again."
      return false
    }
    do {
      let previous = multiConfig
      try prepareInventoryUpgrade()
      try multiConfigStore.save(updated)
      multiConfig = updated
      refreshSavedPipelines(
        catchUpPhotos: updated.needsPhotoCatchUp(
          after: previous, manuallyPaused: photosBackupPaused))
      if previous.routePolicy != updated.routePolicy {
        changingGoogleSwitch = true
        primaryGeneration = UUID()
        Task {
          defer { changingGoogleSwitch = false }
          await stopAdditionalAccounts()
          await stopRelay()
          if multiConfig.messagesGmailEnabled {
            await refreshAdditionalAccounts()
            if isSignedIn {
              await startRelayIfPossible()
              await checkAndResumeBackfillIfNeeded()
            }
          }
        }
      }
      return true
    } catch {
      lastError = error.localizedDescription
      return false
    }
  }

  @discardableResult
  func saveMultiConfig() -> Bool {
    guard multiConfigReadable else { return false }
    do {
      var previous = try multiConfigStore.load()
      previous.pinAssistantLibrary()
      let routingChanged =
        previous.destinations != multiConfig.destinations
        || previous.routePolicy != multiConfig.routePolicy
        || ArchiveSource.allCases.contains {
          previous.primaryID(for: $0) != multiConfig.primaryID(for: $0)
            || previous.secondaryIDs(for: $0) != multiConfig.secondaryIDs(for: $0)
            || previous.isEnabled($0) != multiConfig.isEnabled($0)
        }
      if routingChanged
        && (isRunningPhotosTask || livePhotoTransfers > 0 || isRunningAdditionalSources)
      {
        multiConfig = previous
        lastError = "Wait for the current transfer to finish before changing storage routes."
        return false
      }
      do {
        if routingChanged { try prepareInventoryUpgrade() }
        try multiConfigStore.save(multiConfig)
      } catch {
        multiConfig = previous
        throw error
      }
      appendEvent(.info, "Mac Relay configuration saved")
      refreshSavedPipelines(
        catchUpPhotos: multiConfig.needsPhotoCatchUp(
          after: previous, manuallyPaused: photosBackupPaused))
      return true
    } catch {
      lastError = error.localizedDescription
      return false
    }
  }

  private func refreshSavedPipelines(catchUpPhotos: Bool = false) {
    photosObserver?.stopObserving()
    photosObserver = nil
    photosObserverToken = UUID()
    let refresh = UUID()
    pipelineRefreshToken = refresh
    if catchUpPhotos {
      photoCatchUpPending = true
      UserDefaults.standard.set(true, forKey: "photosBackfillShouldResume")
    }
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
      if photoCatchUpPending, multiConfig.photos.liveWatchEnabled, !photosBackupPaused,
        photosAuthorization.canReadAssets
      {
        runPhotosBackfill(start: .automatic)
      }
      await refreshPhotosMetricsOnly()
      await refreshPipelineSnapshots()
    }
  }

  func updateThrottleConfig(_ newThrottle: RelayThrottleConfig) {
    multiConfig.throttle = newThrottle
    saveMultiConfig()
    if let pipe = photosPipeline {
      Task {
        await pipe.updateThrottleConfig(newThrottle)
      }
    }
  }

  func saveClientSecret() {
    let secret = clientSecretInput
    Task {
      do {
        try await oauth.saveClientSecret(secret)
        hasStoredClientSecret = await oauth.hasClientSecret()
        clientSecretInput = ""
        appendEvent(
          .info,
          hasStoredClientSecret ? "Client secret saved to Keychain" : "Client secret cleared"
        )
      } catch {
        lastError = error.localizedDescription
      }
    }
  }

  func signInWithGoogle() {
    guard configReadable, !isAuthenticating, !googleBusy else { return }
    saveConfig()
    guard !config.oauthClientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      lastError = "Enter your Google OAuth Client ID first."
      return
    }
    isAuthenticating = true
    lastError = nil
    let cid = config.oauthClientID
    let secret = clientSecretInput.isEmpty ? nil : clientSecretInput

    Task {
      defer { isAuthenticating = false }
      do {
        #if os(macOS)
          let (email, _) = try await oauth.authorizeInteractive(
            clientID: cid,
            clientSecret: secret,
            expectedEmail: config.userEmail.isEmpty ? nil : config.userEmail,
            excludedEmails: googleDestinations.map { $0.config.userEmail }
          )
          if !email.isEmpty {
            config.userEmail = email
          }
          clientSecretInput = ""
          saveConfig()
          await refreshStatus()
          appendEvent(.info, "Signed in to Google as \(config.userEmail)")
          await startRelayIfPossible()
        #endif
      } catch {
        lastError = error.localizedDescription
        appendEvent(.error, "Google sign-in failed: \(error.localizedDescription)")
      }
    }
  }

  func signOut() {
    guard !googleBusy, !isAuthenticating else { return }
    isAuthenticating = true
    Task {
      defer { isAuthenticating = false }
      await stopRelay()
      do {
        try await oauth.signOut()
        isSignedIn = false
        statusMessage = "Signed out"
        appendEvent(.info, "Signed out of Google")
      } catch {
        lastError = error.localizedDescription
      }
    }
  }

  func startRelayIfPossible() async {
    guard configReadable, multiConfigReadable, !isRelayRunning, !startingPrimary, !googleStopping,
      multiConfig.messagesGmailEnabled
    else { return }
    let effective = primaryDeliveryConfig
    guard effective.relayIMessages || effective.relaySMS || effective.enableContactEnrichmentSync
    else {
      statusMessage = "No permitted flows"
      return
    }
    guard !isPaused else {
      statusMessage = "Paused"
      return
    }
    startingPrimary = true
    defer { startingPrimary = false }
    let generation = primaryGeneration
    guard await oauth.isSignedIn() else {
      statusMessage = "Sign in required"
      return
    }
    #if os(macOS)
      let granted = AppleContactsDirectory.isAuthorized
      contactsAuthorized = granted
      if granted {
        contactsDirectory.reload()
        indexedContactHandles = contactsDirectory.indexedHandleCount
      }
    #endif
    do {
      guard generation == primaryGeneration, multiConfig.messagesGmailEnabled else { return }
      let dbPath = config.messagesDBPath ?? MessageStore.defaultPath
      let msgStore = try MessageStore(path: dbPath)
      let rStore = try RelayStore()
      let gmail = LiveGmailClient(oauth: oauth)
      let people = LivePeopleClient(oauth: oauth)

      let service = RelayService(
        messageStore: msgStore,
        relayStore: rStore,
        gmailClient: gmail,
        peopleClient: people,
        contactsDirectory: primaryContactDirectory,
        config: primaryDeliveryConfig,
        onEvent: { [weak self] event in
          Task { @MainActor in
            self?.appendEvent(event.level, event.summary)
            await self?.refreshStatsOnly()
          }
        }
      )
      self.relayService = service
      let msgPipe = MessagesGmailPipeline(
        relayService: service,
        statsProvider: { try? RelayStore().statsSnapshot() },
        serviceFactory: { service }
      )
      self.messagesPipeline = msgPipe
      if let supervisor {
        await supervisor.register(msgPipe)
      }
      guard generation == primaryGeneration, multiConfig.messagesGmailEnabled else { return }
      await service.start()
      guard generation == primaryGeneration else {
        await service.stop()
        return
      }
      isRelayRunning = true
      isPaused = false
      statusMessage = config.dryRun ? "Running (Dry-Run)" : "Active"
      lastError = nil
      await refreshPipelineSnapshots()
    } catch {
      lastError = error.localizedDescription
      statusMessage = "Error (check Full Disk Access)"
      appendEvent(.error, "Could not start Messages relay: \(error.localizedDescription)")
    }
  }

  func stopRelay() async {
    primaryGeneration = UUID()
    backfillTask?.cancel()
    let service = relayService
    relayService = nil
    messagesPipeline = nil
    await supervisor?.unregister(id: "messages_gmail")
    await service?.stop()
    isRelayRunning = false
    statusMessage = isPaused ? "Paused" : "Stopped"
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

  private func startPersistentHealthMonitor() {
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

  // Rechecks must be passive. Only the selected permission button may request access.
  func recheckPermissions() async {
    guard !isBootstrappingPermissions else { return }
    isBootstrappingPermissions = true
    defer { isBootstrappingPermissions = false }
    await runPersistentHealthTick()
  }

  func requestLocalNetworkPermission() {
    Task {
      #if os(macOS)
        NSApp.activate(ignoringOtherApps: true)
      #endif
      let state = await LocalNetworkPermissionChecker.checkAndPrompt(timeoutSeconds: 5.0)
      localNetworkStatus = state
      if state == .denied {
        lastError =
          "Local Network access was denied. Enable Mac Relay in System Settings -> Privacy & Security -> Local Network."
      } else if state == .granted {
        lastError = nil
        appendUnifiedEvent(
          PipelineEvent(
            pipelineID: "permissions", level: .info,
            summary: "Local Network (LAN) access granted"))
      }
    }
  }

  func openLocalNetworkSettings() {
    #if os(macOS)
      if let url = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")
      {
        NSWorkspace.shared.open(url)
      }
    #endif
  }

  func togglePause() {
    guard multiConfig.messagesGmailEnabled else { return }
    guard let service = relayService else {
      isPaused = false
      UserDefaults.standard.set(false, forKey: primaryPauseKey)
      Task { await startRelayIfPossible() }
      return
    }
    let nextPaused = !isPaused
    isPaused = nextPaused
    UserDefaults.standard.set(nextPaused, forKey: primaryPauseKey)
    statusMessage = nextPaused ? "Paused" : (config.dryRun ? "Running (Dry-Run)" : "Active")
    Task {
      await service.setPaused(nextPaused)
      await refreshPipelineSnapshots()
    }
  }

  func runContactsSync(dryRun: Bool) {
    guard multiConfig.messagesGmailEnabled, isSignedIn,
      primaryDeliveryConfig.enableContactEnrichmentSync
    else {
      return
    }
    isSyncingContacts = true
    lastError = nil
    Task {
      defer { isSyncingContacts = false }
      do {
        #if os(macOS)
          guard AppleContactsDirectory.isAuthorized else {
            lastError = "Allow Contacts access in Connections to sync contacts."
            return
          }
        #endif
        let service = try await ensureServiceForOneOff()
        let report = try await service.runContactSync(dryRun: dryRun)
        contactSyncPreview = report
        await refreshStatsOnly()
      } catch {
        lastError = error.localizedDescription
        appendEvent(.error, "Contacts sync failed: \(error.localizedDescription)")
      }
    }
  }

  func runBackfill(sinceOverride: Date? = nil) {
    guard !isPaused, multiConfig.messagesGmailEnabled, isSignedIn, !isBackfilling,
      primaryDeliveryConfig.relayIMessages || primaryDeliveryConfig.relaySMS
    else { return }
    isBackfilling = true
    backfillProgress = nil
    lastError = nil
    let since = sinceOverride ?? backfillSinceDate
    backfillTask = Task(priority: .utility) { [weak self] in
      guard let self else { return }
      defer {
        self.isBackfilling = false
        self.backfillTask = nil
      }
      do {
        #if os(macOS)
          let granted = AppleContactsDirectory.isAuthorized
          self.contactsAuthorized = granted
          if granted {
            self.contactsDirectory.reload()
            self.indexedContactHandles = self.contactsDirectory.indexedHandleCount
          }
        #endif
        let service = try await self.ensureServiceForOneOff()
        let final = try await service.runBackfill(since: since) { [weak self] prog in
          Task { @MainActor in
            self?.backfillProgress = prog
          }
        }
        self.backfillProgress = final
        await self.refreshStatsOnly()
      } catch {
        self.lastError = error.localizedDescription
        self.appendEvent(.error, "Backfill failed: \(error.localizedDescription)")
      }
    }
  }

  func cancelBackfill() {
    backfillTask?.cancel()
    backfillTask = nil
    isBackfilling = false
    if let rStore = try? RelayStore() {
      try? rStore.clearActiveBackfillJob()
    }
    appendEvent(.info, "Backfill cancelled by user")
  }

  // MARK: - Photos & Multi-Destination Actions

  func rebuildPhotosPipelineIfConfigured() async -> PhotosRelayPipeline? {
    var available: [(DestinationConfig, any ArchiveDestination)] = []
    var unavailable: [String] = []
    for config in multiConfig.activeDestinations(for: .photos) {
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
        photosPipelineState = snap.state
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

  func pausePhotosPipeline() {
    photoCatchUpPending = false
    isPhotosPaused = true
    UserDefaults.standard.set(true, forKey: "photosBackfillUserPaused")
    UserDefaults.standard.set(false, forKey: "photosBackfillShouldResume")
    photosPipelineState = .paused
    photosTaskMessage = "Paused by user (checkpoint preserved)"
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
    isPhotosPaused = false
    photosTask?.cancel()
    if isRunningPhotosBackup {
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
          "Pilot done: scanned=\(report.scannedAssets), created=\(report.revisionsCreated), skipped=\(report.skippedIdentical), pending=\(report.pendingAssets), conflicts=\(report.conflictAssets)"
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

  func runPhotosBackfill(start: PhotosBackfillStart = .userInitiated) {
    guard !isRunningPhotosTask, multiConfig.photos.enabled,
      start == .userInitiated || !photosBackupPaused,
      multiConfig.activeDestinations(for: .photos).first != nil
    else { return }
    isRunningPhotosTask = true
    isRunningPhotosBackup = true
    photoCatchUpPending = false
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
      guard let pipe = await rebuildPhotosPipelineIfConfigured() else {
        photosBackupFailure = "Check that your primary storage is set up and available."
        photosTaskMessage = "Couldn’t open the archive."
        photosPipelineState = .idle
        await refreshPipelineSnapshots()
        return
      }
      do {
        try Task.checkCancellation()
        await pipe.setUserPaused(false)
        let report = try await pipe.runBoundedBackfill(
          batchSize: multiConfig.photos.batchSize, start: start)
        lastPilotReport = report
        lastReconciliationReport = try await pipe.generateReconciliationReport(
          writeReportFile: true)
        let snap = await pipe.healthSnapshot()
        photosPipelineState = snap.state
        if snap.state == .pausedPower || snap.state == .pausedSchedule || snap.state == .paused {
          photosTaskMessage =
            "\(snap.state.displayLabel): created=\(report.revisionsCreated), remaining pending will auto-resume."
        } else {
          if report.secondaryDeliveriesFailed > 0 {
            photosBackupFailure =
              "An additional copy failed. Retry to catch up without repeating completed copies."
          } else if report.conflictAssets > 0 {
            photosBackupFailure = "Check the conflicting copies before retrying."
          } else if report.pendingAssets > 0, let failure = snap.errorMessage {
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
        photosBackupFailure = error.localizedDescription
        photosProgress = nil
        photosPipelineState = .error
        photosTaskMessage =
          "Check Photos access and your archive connection, then retry the backup."
        appendEvent(.warning, photosTaskMessage)
        await refreshPhotosMetricsOnly()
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
          "Reconciled \(report.counts.totalBaseline) assets (\(report.counts.verifiedCount) verified, \(report.counts.pendingCount + report.counts.discoveredCount) pending, \(report.counts.excludedCount) excluded)"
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

  func addEndpoint(to destinationID: String, label: String, shareURL: String) {
    let trimmedURL = shareURL.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedURL.isEmpty,
      let idx = multiConfig.destinations.firstIndex(where: { $0.id == destinationID })
    else { return }
    let effectiveLabel =
      label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? "Endpoint \(multiConfig.destinations[idx].shareEndpoints.count + 1)" : label
    multiConfig.destinations[idx].shareEndpoints.append(
      NetworkShareEndpoint(label: effectiveLabel, shareURL: trimmedURL)
    )
    saveMultiConfig()
  }

  func removeEndpoint(from destinationID: String, endpointID: String) {
    guard let idx = multiConfig.destinations.firstIndex(where: { $0.id == destinationID }) else {
      return
    }
    multiConfig.destinations[idx].shareEndpoints.removeAll { $0.id == endpointID }
    saveMultiConfig()
  }

  func addImmichEndpoint(to destinationID: String, label: String, serverURL: String) {
    let normalizedURL = ImmichDestination.normalizeServerURL(serverURL)
    guard !normalizedURL.isEmpty,
      let idx = multiConfig.destinations.firstIndex(where: { $0.id == destinationID })
    else { return }
    let effectiveLabel =
      label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? "Server \(multiConfig.destinations[idx].immichEndpoints.count + 1)"
      : label.trimmingCharacters(in: .whitespacesAndNewlines)
    multiConfig.destinations[idx].immichEndpoints.append(
      NetworkShareEndpoint(label: effectiveLabel, shareURL: normalizedURL)
    )
    saveMultiConfig()
  }

  @discardableResult
  func upsertDestination(
    _ config: DestinationConfig,
    makePhotosPrimary: Bool? = nil
  ) -> Bool {
    guard multiConfigReadable, !config.id.isEmpty else {
      lastError = "Check storage settings and try again."
      return false
    }
    let previous = multiConfig
    if let idx = multiConfig.destinations.firstIndex(where: { $0.id == config.id }) {
      multiConfig.destinations[idx] = config
    } else {
      multiConfig.destinations.append(config)
    }

    if let makePhotosPrimary {
      if makePhotosPrimary {
        multiConfig.selectPrimary(config.id, for: .photos)
      } else if multiConfig.photos.primaryDestinationID == config.id {
        multiConfig.selectPrimary(nil, for: .photos)
      }
    }

    guard saveMultiConfig() else {
      multiConfig = previous
      return false
    }
    appendUnifiedEvent(
      PipelineEvent(
        pipelineID: "destinations",
        level: .info,
        summary: "Saved destination '\(config.name)' (\(config.kind.displayName))"
      ))
    return true
  }

  func deleteDestination(id: String) {
    let previous = multiConfig
    multiConfig.removeStorage(id)
    guard saveMultiConfig() else {
      multiConfig = previous
      return
    }
    destinationHealthResults.removeValue(forKey: id)
  }

  func hasDestinationSecret(account: String) -> Bool {
    DestinationSecretStore().hasSecret(account: account)
  }

  func testDraftDestination(
    _ cfg: DestinationConfig,
    transientImmichAPIKey: String? = nil,
    transientS3AccessKey: String? = nil,
    transientS3SecretKey: String? = nil,
    transientResticPassword: String? = nil
  ) async -> Result<String, Error> {
    do {
      let dest = try makeDestination(
        from: cfg,
        transientImmichAPIKey: transientImmichAPIKey,
        transientS3AccessKey: transientS3AccessKey,
        transientS3SecretKey: transientS3SecretKey,
        transientResticPassword: transientResticPassword
      )
      let health = try await dest.checkHealth()
      return .success(health.detail)
    } catch {
      return .failure(error)
    }
  }

  func probeImmichEndpoint(
    _ raw: String,
    allowSelfSignedTLS: Bool
  ) async -> EndpointProbeResult {
    await ImmichEndpointProbe.probe(
      raw,
      allowSelfSignedTLS: allowSelfSignedTLS,
      timeoutSeconds: 2.2
    )
  }

  func scanNetworkForServices(
    serviceTypes: Set<DiscoveredServiceType> = Set(DiscoveredServiceType.allCases),
    includeExtendedPorts: Bool = false,
    allowSelfSignedTLS: Bool = false
  ) async -> DiscoveryScanResult {
    let engine = ServiceDiscoveryEngine(
      providers: ServiceDiscoveryEngine.defaultProviders(allowSelfSignedTLS: allowSelfSignedTLS),
      transportFactory: { _ in
        URLSessionHTTPTransport(allowSelfSignedTLS: allowSelfSignedTLS)
      }
    )
    let options = DiscoveryScanOptions(
      serviceTypes: serviceTypes,
      includeBonjour: true,
      includeLANSubnet: true,
      includeTailscale: true,
      includeExtendedPorts: includeExtendedPorts
    )
    return await engine.scan(options: options)
  }

  func removeImmichEndpoint(from destinationID: String, endpointID: String) {
    guard let idx = multiConfig.destinations.firstIndex(where: { $0.id == destinationID }) else {
      return
    }
    multiConfig.destinations[idx].immichEndpoints.removeAll { $0.id == endpointID }
    saveMultiConfig()
  }

  func setPrimaryPhotosDestination(_ destinationID: String) {
    let previous = multiConfig
    multiConfig.selectPrimary(destinationID, for: .photos)
    guard multiConfig.primaryID(for: .photos) == destinationID, saveMultiConfig() else {
      multiConfig = previous
      return
    }
    appendUnifiedEvent(
      PipelineEvent(
        pipelineID: "photos_archive", level: .info,
        summary: "Set Photos primary destination to \(destinationID)"))
  }

  @discardableResult
  func saveImmichAPIKey(account: String, apiKey: String) -> Bool {
    let clean = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty else { return true }
    do {
      try DestinationSecretStore().saveSecret(Data(clean.utf8), account: account)
      appendUnifiedEvent(
        PipelineEvent(
          pipelineID: "destinations", level: .info,
          summary: "Saved Immich API Key to Keychain for '\(account)'"))
      return true
    } catch {
      lastError = error.localizedDescription
      return false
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
            "2-way sync complete: imported=\(rep.importedAssets), favorites=\(rep.favoritesSyncedToApple), dates/GPS=\(rep.datesOrLocationsSyncedToApple), albums=\(rep.albumsSyncedToApple)"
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

  func toggleRelayCardPause(id: String) {
    switch id {
    case "messages_gmail":
      togglePause()
    case "photos_archive":
      togglePhotosPause()
    case "voice_memos":
      multiConfig.additionalSources.voiceMemosEnabled.toggle()
      saveMultiConfig()
    case "apple_notes":
      multiConfig.additionalSources.notesEnabled.toggle()
      saveMultiConfig()
    case "contacts_snapshot":
      multiConfig.additionalSources.contactsSnapshotEnabled.toggle()
      saveMultiConfig()
    default:
      break
    }
  }

  func runRelayCardAction(id: String) {
    switch id {
    case "messages_gmail":
      if isBackfilling {
        cancelBackfill()
      } else {
        runBackfill()
      }
    case "photos_archive":
      if isRunningPhotosTask {
        cancelPhotosTask()
      } else {
        runPhotosBackfill()
      }
    case "voice_memos", "apple_notes", "contacts_snapshot":
      runAdditionalSourcesNow()
    default:
      break
    }
  }

  func testDestinationHealth(_ destConfig: DestinationConfig) {
    destinationHealthResults[destConfig.id] = "Probing endpoints & mounting…"
    Task {
      do {
        let dest = try makeDestination(from: destConfig)
        let health = try await dest.checkHealth()
        destinationHealthResults[destConfig.id] = "OK: \(health.detail)"
      } catch {
        destinationHealthResults[destConfig.id] = "ERROR: \(error.localizedDescription)"
      }
    }
  }

  func detectVolumeUUID(forPath path: String) -> String? {
    AtomicFilesystemDestination.defaultVolumeUUID(for: URL(fileURLWithPath: path))
  }

  @discardableResult
  func saveS3Credentials(account: String, accessKeyID: String, secretKey: String) -> Bool {
    do {
      let creds = S3Credentials(accessKeyID: accessKeyID, secretAccessKey: secretKey)
      let data = try JSONEncoder().encode(creds)
      try DestinationSecretStore().saveSecret(data, account: account)
      appendUnifiedEvent(
        PipelineEvent(
          pipelineID: "destinations", level: .info,
          summary: "Saved S3 credentials to Keychain for '\(account)'"))
      return true
    } catch {
      lastError = error.localizedDescription
      return false
    }
  }

  @discardableResult
  func saveResticPassword(account: String, password: String) -> Bool {
    do {
      try DestinationSecretStore().saveSecret(Data(password.utf8), account: account)
      appendUnifiedEvent(
        PipelineEvent(
          pipelineID: "destinations", level: .info,
          summary: "Saved Restic passphrase to Keychain for '\(account)'"))
      return true
    } catch {
      lastError = error.localizedDescription
      return false
    }
  }

  func runAdditionalSourcesNow() {
    guard !isRunningAdditionalSources else { return }
    isRunningAdditionalSources = true
    additionalSourcesResult = nil
    lastError = nil

    Task {
      defer { isRunningAdditionalSources = false }
      let staging = StagingManager()
      var parts: [String] = []
      var failures = 0
      let upgradeFailed: Bool
      do {
        try prepareInventoryUpgrade()
        try await inventoryUpgrade?.value
        upgradeFailed = false
        inventoryUpgrade = nil
      } catch {
        upgradeFailed = true
      }
      for source in [ArchiveSource.voiceMemos, .notes, .contacts] {
        for destination in multiConfig.activeDestinations(for: source) {
          let name = source.rawValue + " → " + destination.name
          do {
            if upgradeFailed {
              let snapshot = pendingInventoryBinding ?? multiConfig
              try await Task.detached(priority: .utility) {
                try SourcesInventoryStore.migrateLegacyIfNeeded(
                  config: snapshot, destinationID: destination.id)
              }.value
            }
            let detail = try await backUp(source, to: destination, staging: staging)
            parts.append(name + " · " + detail)
          } catch {
            failures += 1
            parts.append(name + " · " + error.localizedDescription)
          }
        }
      }
      additionalSourcesResult =
        parts.isEmpty ? "No active backup routes." : parts.joined(separator: "\n")
      if failures > 0 {
        lastError = "Some backups failed. Check the affected copies in Mac backups and retry."
      }
      await refreshPhotosMetricsOnly()
    }
  }

  private func backUp(
    _ source: ArchiveSource, to destCfg: DestinationConfig,
    staging: StagingManager
  ) async throws -> String {
    let inv = try SourcesInventoryStore(destinationID: destCfg.id)
    let dest = try makeDestination(from: destCfg)
    switch source {
    case .voiceMemos:
      let vm = VoiceMemosSource(
        recordingsDirectory: URL(
          fileURLWithPath: multiConfig.additionalSources.voiceMemosSourcePath, isDirectory: true
        ),
        inventoryStore: inv,
        stagingManager: staging,
        destination: dest
      )
      let r = try await vm.syncOnce()
      return "+\(r.revisionsCreated)/\(r.scanned)"
    case .notes:
      let notes = AppleNotesSource(
        noteStoreDatabasePath: multiConfig.additionalSources.notesDatabasePath,
        inventoryStore: inv,
        stagingManager: staging,
        destination: dest
      )
      let r = try await notes.syncOnce()
      return "+\(r.revisionsCreated)/\(r.scanned)"
    case .contacts:
      #if os(macOS)
        let provider = LiveAppleContactsSnapshotProvider(defaultRegion: config.defaultRegion)
      #else
        let provider = InMemoryContactsSnapshotProvider(records: [])
      #endif
      let cs = ContactsSnapshotSource(
        provider: provider,
        inventoryStore: inv,
        stagingManager: staging,
        destination: dest
      )
      let r = try await cs.snapshotNow()
      return "\(r.contactCount) (\(r.createdNewRevision ? "new rev" : "unchanged"))"
    case .photos: throw DestinationError.invalidConfiguration("Use the Photos backup controls.")
    }
  }

  private func selectedPrimaryDestinationConfig() -> DestinationConfig? {
    multiConfig.activeDestinations(for: .photos).first
  }

  private func makeDestination(
    from cfg: DestinationConfig,
    transientImmichAPIKey: String? = nil,
    transientS3AccessKey: String? = nil,
    transientS3SecretKey: String? = nil,
    transientResticPassword: String? = nil
  ) throws -> any ArchiveDestination {
    switch cfg.kind {
    case .immich:
      guard !cfg.immichEndpoints.isEmpty else {
        throw DestinationError.invalidConfiguration(
          "Immich destination '\(cfg.name)' requires at least one server URL.")
      }
      let cleanKey = transientImmichAPIKey?.trimmingCharacters(in: .whitespacesAndNewlines)
      let creds: any ImmichCredentialProviding =
        if let cleanKey, !cleanKey.isEmpty {
          StaticImmichCredentialProvider(cleanKey)
        } else {
          KeychainImmichCredentialProvider()
        }
      return ImmichDestination(
        id: cfg.id,
        name: cfg.name,
        endpoints: cfg.immichEndpoints,
        features: ImmichSyncFeatureFlags(
          deviceID: cfg.immichDeviceID,
          syncAlbums: cfg.immichSyncAlbums,
          syncStacks: cfg.immichSyncStacks,
          syncTags: cfg.immichSyncTags,
          syncPeopleAndFaces: cfg.immichSyncPeopleAndFaces
        ),
        keychainAccount: cfg.keychainAccount,
        credentialProvider: creds,
        transport: URLSessionHTTPTransport(allowSelfSignedTLS: cfg.immichAllowSelfSignedTLS),
        preferredLibrary: multiConfig.routePolicy.preferredLibrary(for: cfg.id),
        syncFavorites: cfg.immichTwoWayFavorites
          && multiConfig.routePolicy.permits(from: .storage(cfg.id), to: .photos),
        syncDatesAndLocations: cfg.immichTwoWayDatesAndLocations
          && multiConfig.routePolicy.permits(from: .storage(cfg.id), to: .photos)
      )
    case .smbNAS:
      let hasEndpoints = !cfg.shareEndpoints.isEmpty
      guard hasEndpoints || !cfg.rootPath.isEmpty else {
        throw DestinationError.invalidConfiguration(
          "Destination '\(cfg.name)' requires a root path or at least one failover endpoint.")
      }
      let fallbackPath =
        cfg.rootPath.isEmpty
        ? RelayCorePaths.managedMountsDirectory.appendingPathComponent(cfg.id, isDirectory: true)
          .path
        : cfg.rootPath
      return AtomicFilesystemDestination(
        id: cfg.id,
        name: cfg.name,
        kind: .smbNAS,
        rootURL: URL(fileURLWithPath: fallbackPath, isDirectory: true),
        shareEndpoints: cfg.shareEndpoints,
        archiveSubpath: cfg.archiveSubpath,
        autoMountEnabled: cfg.autoMountEnabled,
        requireNetworkFilesystem: cfg.requireNetworkFilesystem || hasEndpoints,
        expectedVolumeUUID: cfg.expectedVolumeUUID,
        mountManager: NetworkMountManager.shared
      )
    case .localVolume:
      guard !cfg.rootPath.isEmpty else {
        throw DestinationError.invalidConfiguration("Destination '\(cfg.name)' has empty path.")
      }
      return LocalVolumeDestination(
        id: cfg.id,
        name: cfg.name,
        rootURL: URL(fileURLWithPath: cfg.rootPath, isDirectory: true),
        expectedVolumeUUID: cfg.expectedVolumeUUID ?? ""
      )
    case .s3Compatible:
      let cleanAK = transientS3AccessKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let cleanSK = transientS3SecretKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let s3Creds: any S3CredentialProviding =
        (!cleanAK.isEmpty && !cleanSK.isEmpty)
        ? StaticS3CredentialProvider(
          S3Credentials(accessKeyID: cleanAK, secretAccessKey: cleanSK))
        : KeychainS3CredentialProvider()
      return S3CompatibleDestination(
        id: cfg.id,
        name: cfg.name,
        endpoint: cfg.s3Endpoint,
        bucket: cfg.s3Bucket,
        region: cfg.s3Region,
        prefix: cfg.s3Prefix,
        forcePathStyle: cfg.s3ForcePathStyle,
        keychainAccount: cfg.keychainAccount,
        credentialProvider: s3Creds
      )
    case .restic:
      let cleanPW = transientResticPassword?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let resticCreds: any ResticPasswordProviding =
        !cleanPW.isEmpty
        ? StaticResticPasswordProvider(cleanPW) : KeychainResticPasswordProvider()
      return ResticDestination(
        id: cfg.id,
        name: cfg.name,
        repository: cfg.resticRepo,
        binaryPath: cfg.resticBinaryPath,
        keychainAccount: cfg.keychainAccount,
        passwordProvider: resticCreds
      )
    }
  }

  // MARK: - LaunchAgent, URLs, Permissions

  func setLaunchAtLogin(_ enabled: Bool) {
    do {
      if enabled {
        let appPath = Bundle.main.executablePath ?? CommandLine.arguments.first ?? ""
        try launchAgent.install(programArguments: [appPath])
      } else {
        try launchAgent.uninstall()
      }
      launchAgentInstalled = launchAgent.isInstalled()
      config.launchAtLogin = launchAgentInstalled
      saveConfig()
    } catch {
      lastError = error.localizedDescription
    }
  }

  func openLogsFolder() {
    #if os(macOS)
      try? FileManager.default.createDirectory(
        at: RelayCorePaths.logsDirectory, withIntermediateDirectories: true)
      NSWorkspace.shared.open(RelayCorePaths.logsDirectory)
    #endif
  }

  func openConfigFile() {
    #if os(macOS)
      if !FileManager.default.fileExists(atPath: RelayPaths.configFile.path) {
        saveConfig()
      }
      NSWorkspace.shared.activateFileViewerSelecting([RelayPaths.configFile])
    #endif
  }

  func openMultiConfigFile() {
    #if os(macOS)
      if !FileManager.default.fileExists(atPath: RelayCorePaths.configFile.path) {
        saveMultiConfig()
      }
      NSWorkspace.shared.activateFileViewerSelecting([RelayCorePaths.configFile])
    #endif
  }

  func openStateFolder() {
    #if os(macOS)
      try? FileManager.default.createDirectory(
        at: RelayCorePaths.appSupportDirectory, withIntermediateDirectories: true)
      NSWorkspace.shared.open(RelayCorePaths.appSupportDirectory)
    #endif
  }

  func openGitHubRepo() {
    #if os(macOS)
      if let url = URL(string: "https://github.com/tvanroo/imsg-relay") {
        NSWorkspace.shared.open(url)
      }
    #endif
  }

  var cloudAgentBootstrapPrompt: String {
    let label = config.rootLabel.isEmpty ? "iMessage" : config.rootLabel
    return
      "My selected conversations from Messages are archived read-only in my Gmail under the `\(label)` label (plus `\(label)/Group` for group chats and `\(label)/SMS` for SMS). Whenever I ask about my texts, messages, or conversations with someone, search my Gmail using `label:\(label)` or `from:email OR to:email` (phone-only contacts use `<digits>@imessage.local`, and long threads roll over into `Part 2`, `Part 3`, etc. with a quoted recap). Never attempt to reply to `@imessage.local` addresses — they are read-only archives."
  }

  func copyCloudAgentPrompt() {
    #if os(macOS)
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(cloudAgentBootstrapPrompt, forType: .string)
      appendEvent(.info, "Copied Cloud AI prompt to clipboard")
    #endif
  }

  func requestContactsPermission() {
    Task {
      #if os(macOS)
        NSApp.activate(ignoringOtherApps: true)
        let granted = await AppleContactsDirectory.requestAccessIfNeeded()
        contactsAuthorized = granted
        if granted {
          contactsDirectory.reload()
          indexedContactHandles = contactsDirectory.indexedHandleCount
          appendEvent(.info, "Apple Contacts authorized (\(indexedContactHandles) handles indexed)")
        } else {
          lastError =
            "Apple Contacts access denied. Enable Mac Relay in System Settings -> Privacy & Security -> Contacts."
        }
      #endif
    }
  }

  func requestPhotosPermission() {
    Task {
      #if os(macOS)
        NSApp.activate(ignoringOtherApps: true)
        let enricher = LivePhotosSQLiteEnricher(
          databasePath: multiConfig.photos.resolvedPhotosDatabasePath)
        let lib = LivePhotosLibraryProvider(metadataEnricher: enricher)
        let state = await lib.requestAuthorizationIfNeeded()
        photosAuthorization = state
        if state.canReadAssets {
          lastError = nil
          appendUnifiedEvent(
            PipelineEvent(
              pipelineID: "photos_archive", level: .info,
              summary: "Apple Photos access authorized (\(state.rawValue))"))
          if let pipe = await rebuildPhotosPipelineIfConfigured() {
            await supervisor?.register(pipe)
            startPhotosObserverIfAuthorized(pipeline: pipe)
          }
        } else {
          lastError =
            "Apple Photos access is \(state.rawValue). Enable Mac Relay in System Settings -> Privacy & Security -> Photos."
        }
      #endif
    }
  }

  func revealAppInFinder() {
    #if os(macOS)
      NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    #endif
  }

  func relaunchApp() {
    #if os(macOS)
      let bundleURL = Bundle.main.bundleURL
      Task {
        markCleanShutdownSync()
        await stopAllPipelines()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-n", bundleURL.path]
        try? proc.run()
        NSApplication.shared.terminate(nil)
      }
    #endif
  }

  func refreshStatus() async {
    isSignedIn = await oauth.isSignedIn() && configReadable
    hasStoredClientSecret = await oauth.hasClientSecret()
    launchAgentInstalled = launchAgent.isInstalled()
    let dbPath = config.messagesDBPath ?? MessageStore.defaultPath
    fullDiskAccessGranted = (try? MessageStore(path: dbPath)) != nil
    contactsAuthorized = AppleContactsDirectory.isAuthorized
    if contactsAuthorized {
      contactsDirectory.reload()
      indexedContactHandles = contactsDirectory.indexedHandleCount
    }
    #if os(macOS)
      let enricher = LivePhotosSQLiteEnricher(
        databasePath: multiConfig.photos.resolvedPhotosDatabasePath)
      photosAuthorization = await LivePhotosLibraryProvider(metadataEnricher: enricher)
        .authorizationStatus()
    #endif
    await refreshStatsOnly()
    await refreshPhotosMetricsOnly()
  }

  func openFullDiskAccessSettings() {
    #if os(macOS)
      if let url = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")
      {
        NSWorkspace.shared.open(url)
      }
    #endif
  }

  func openContactsSettings() {
    #if os(macOS)
      if let url = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Contacts")
      {
        NSWorkspace.shared.open(url)
      }
    #endif
  }

  func openPhotosSettings() {
    #if os(macOS)
      if let url = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos")
      {
        NSWorkspace.shared.open(url)
      }
    #endif
  }

  func runLiveSmokeTest() {
    guard multiConfig.messagesGmailEnabled, primaryDeliveryConfig.enableContactEnrichmentSync,
      primaryDeliveryConfig.relayIMessages || primaryDeliveryConfig.relaySMS, isSignedIn,
      !isRunningSmokeTest
    else { return }
    isRunningSmokeTest = true
    smokeTestResult = nil
    lastError = nil
    let cid = config.oauthClientID
    let rootLabel = config.rootLabel
    let email = config.userEmail.isEmpty ? "me@imessage.local" : config.userEmail

    Task { [weak self] in
      guard let self else { return }
      defer { self.isRunningSmokeTest = false }
      do {
        let gmail = LiveGmailClient(oauth: self.oauth)
        let people = LivePeopleClient(oauth: self.oauth)

        let labels = try await gmail.ensureLabels(names: [rootLabel], clientID: cid)
        guard let labelID = labels[rootLabel] else {
          throw GmailClientError.invalidResponse
        }

        let runID = String(UUID().uuidString.prefix(8))
        let msg1ID = "<imsg.smoke1.\(runID)@imessage.local>"
        let msg2ID = "<imsg.smoke2.\(runID)@imessage.local>"
        let subject = "iMessage Relay Smoke Test (\(runID))"
        let now = EmailBuilder.rfc2822Date(Date())

        let mime1 = Data(
          """
          From: "iMsg Relay Test" <test@imessage.local>\r
          To: \(email)\r
          Subject: \(subject)\r
          Date: \(now)\r
          Message-ID: \(msg1ID)\r
          MIME-Version: 1.0\r
          Content-Type: text/plain; charset="UTF-8"\r
          \r
          Smoke test message 1 of 2 (thread start).\r
          """.utf8)
        let res1 = try await gmail.importMessage(
          rawMime: mime1, labelIDs: [labelID], threadID: nil, clientID: cid)

        let mime2 = Data(
          """
          From: \(email)\r
          To: "iMsg Relay Test" <test@imessage.local>\r
          Subject: \(subject)\r
          Date: \(now)\r
          Message-ID: \(msg2ID)\r
          In-Reply-To: \(msg1ID)\r
          References: \(msg1ID)\r
          MIME-Version: 1.0\r
          Content-Type: text/plain; charset="UTF-8"\r
          \r
          Smoke test message 2 of 2 (reply in same thread).\r
          """.utf8)
        let res2 = try await gmail.importMessage(
          rawMime: mime2, labelIDs: [labelID], threadID: res1.threadID, clientID: cid)

        let contacts = try await people.listConnections(clientID: cid)
        let passed = (res1.threadID == res2.threadID)
        let msg =
          passed
          ? "Passed: Gmail label '\(rootLabel)' OK, 2-message threading OK, People API OK (\(contacts.count) contacts)."
          : "Warning: Messages inserted but thread IDs differed."
        self.smokeTestResult = msg
        self.appendEvent(.info, "Smoke test: \(msg)")
      } catch {
        self.lastError = error.localizedDescription
        self.appendEvent(.error, "Smoke test failed: \(error.localizedDescription)")
      }
    }
  }

  func extractActivationURL(from errorText: String) -> URL? {
    let pattern = #"https://console\.(?:developers|cloud)\.google\.com/[^\s"\\]+"#
    guard let regex = try? NSRegularExpression(pattern: pattern),
      let match = regex.firstMatch(
        in: errorText, range: NSRange(errorText.startIndex..<errorText.endIndex, in: errorText)),
      let range = Range(match.range, in: errorText)
    else { return nil }
    return URL(string: String(errorText[range]))
  }

  func refreshStatsOnly() async {
    if let rStore = try? RelayStore(), let snap = try? rStore.statsSnapshot() {
      stats = snap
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

  var relayProgressCards: [RelayCardSnapshot] {
    var cards: [RelayCardSnapshot] = []

    // 1. Messages -> Gmail card
    if multiConfig.messagesGmailEnabled {
      let msgState: PipelineState =
        if !fullDiskAccessGranted {
          .permissionDenied
        } else if !isSignedIn {
          .idle
        } else if isPaused {
          .paused
        } else if isBackfilling {
          .syncing
        } else if isRelayRunning {
          .running
        } else {
          .idle
        }

      let emailSummary =
        config.userEmail.isEmpty
        ? (isSignedIn ? "Gmail Signed In" : "Gmail Sign-In Required")
        : "Gmail · \(config.userEmail)"

      let msgProgressFraction: Double? = nil
      var msgProgressSummary = "Messages -> Gmail ready"
      if let bp = backfillProgress, isBackfilling {
        msgProgressSummary =
          "Backfill: \(bp.scannedMessages) scanned · \(bp.relayedEmails) emails (\(bp.currentChatName))"
      } else if let s = stats {
        msgProgressSummary =
          "\(s.totalRelayedMessages) messages · \(s.trackedThreads) threads · \(s.syncedContacts) contacts"
      } else {
        msgProgressSummary = statusMessage
      }

      cards.append(
        RelayCardSnapshot(
          id: "messages_gmail",
          title: googleDestinations.isEmpty ? "Messages → Gmail" : "Messages → Gmail · Primary",
          systemImage: "bubble.left.and.text.bubble.right",
          tint: .blue,
          destinationSummary: emailSummary,
          state: msgState,
          activeOperation: isBackfilling
            ? "Historical Backfill" : (isRelayRunning ? "Live Watcher" : nil),
          progressFraction: msgProgressFraction,
          progressSummary: msgProgressSummary,
          throughputSummary: config.dryRun ? "Dry-Run Mode" : nil,
          errorMessage: nil,
          isPaused: isPaused,
          isBusy: isBackfilling,
          editSection: .messagesGmail
        )
      )
    }

    if multiConfig.messagesGmailEnabled {
      for account in googleDestinations {
        let active = googleServices[account.id] != nil
        cards.append(
          RelayCardSnapshot(
            id: account.id.uuidString,
            title: account.name.isEmpty ? "Google account" : account.name,
            systemImage: "envelope", tint: .blue, destinationSummary: account.config.userEmail,
            state: active ? .running : (account.isEnabled ? .idle : .paused),
            activeOperation: nil, progressFraction: nil,
            progressSummary: googleStatuses[account.id] ?? "Checking",
            throughputSummary: nil, errorMessage: nil, isPaused: !account.isEnabled, isBusy: false,
            editSection: .messagesGmail))
      }
    }

    // 2. Apple Photos -> Archive card
    let primaryDest = selectedPrimaryDestinationConfig()
    if multiConfig.photos.enabled || primaryDest != nil || isRunningPhotosTask {
      let effectiveState: PipelineState =
        if isRunningPhotosTask {
          photosPipelineState == .idle || photosPipelineState == .running
            ? .syncing : photosPipelineState
        } else if photosBackupPaused {
          .paused
        } else if !photosAuthorization.canReadAssets {
          .permissionDenied
        } else if !multiConfig.photos.enabled {
          .idle
        } else {
          photosPipelineState == .idle && multiConfig.photos.liveWatchEnabled
            ? .running : photosPipelineState
        }

      let destTitle =
        primaryDest.map { "\($0.name) [\($0.kind.displayName)]" }
        ?? "No primary destination selected"

      let counts = photosCounts
      let verified = photosProgress?.verifiedCount ?? counts?.verifiedCount ?? 0
      let total = max(photosProgress?.totalBaseline ?? 0, counts?.totalBaseline ?? 0)
      let pending =
        photosProgress?.pendingCount
        ?? ((counts?.pendingCount ?? 0) + (counts?.discoveredCount ?? 0))

      let fraction: Double? = total > 0 ? min(1.0, Double(verified) / Double(total)) : nil
      let pctText = fraction.map { "\(Int(($0 * 100).rounded()))%" } ?? "—"
      let progressText =
        total > 0
        ? "\(verified) / \(total) verified (\(pctText)) · \(pending) pending"
        : (photosTaskMessage.isEmpty
          ? "Ready — capture baseline or run backfill" : photosTaskMessage)

      var throughputParts: [String] = []
      let isCheckingOnly = (photosProgress?.bytesTransferredInRun ?? 0) == 0
      if let ipm = photosProgress?.itemsPerMinute, ipm > 0 {
        if isCheckingOnly {
          throughputParts.append(String(format: "Checking %.0f/min", ipm))
        } else {
          throughputParts.append(String(format: "%.1f uploaded/min", ipm))
        }
      }
      if !isCheckingOnly, let bps = photosProgress?.bytesPerSecond, bps > 0 {
        throughputParts.append(String(format: "%.1f MB/s", bps / 1_048_576.0))
      }
      if !isCheckingOnly, let eta = photosProgress?.estimatedSecondsRemaining, eta > 1,
        isRunningPhotosTask
      {
        let mins = Int(eta / 60)
        let secs = Int(eta) % 60
        throughputParts.append(mins > 0 ? "ETA ~\(mins)m \(secs)s" : "ETA ~\(secs)s")
      }

      cards.append(
        RelayCardSnapshot(
          id: "photos_archive",
          title: "Apple Photos -> Archive",
          systemImage: primaryDest?.kind.systemImage ?? "photo.on.rectangle.angled",
          tint: primaryDest?.kind.tintColor ?? .indigo,
          destinationSummary: destTitle,
          state: effectiveState,
          activeOperation: photosBackupPaused
            ? photosPauseReason
            : photosProgress?.phase
              ?? (photosTaskMessage.isEmpty ? nil : photosTaskMessage),
          progressFraction: fraction,
          progressSummary: progressText,
          throughputSummary: throughputParts.isEmpty
            ? nil : throughputParts.joined(separator: " · "),
          errorMessage: photosErrorMessage,
          isPaused: effectiveState == .paused || isPhotosPaused,
          isBusy: isRunningPhotosTask,
          editSection: .photosArchive
        )
      )
    }

    // 3. Enabled Additional Sources
    let add = multiConfig.additionalSources
    if add.voiceMemosEnabled {
      let destName =
        multiConfig.activePrimary(for: .voiceMemos)?.name ?? "Select destination"
      let vCount = additionalSourcesVerifiedCounts[.voiceMemos] ?? 0
      cards.append(
        RelayCardSnapshot(
          id: "voice_memos",
          title: "Voice Memos -> Archive",
          systemImage: "waveform",
          tint: .pink,
          destinationSummary: destName,
          state: isRunningAdditionalSources ? .syncing : .running,
          activeOperation: isRunningAdditionalSources ? "Archiving recordings..." : nil,
          progressFraction: nil,
          progressSummary: "\(vCount) recordings verified",
          throughputSummary: nil,
          errorMessage: nil,
          isPaused: false,
          isBusy: isRunningAdditionalSources,
          editSection: .additionalSources
        )
      )
    }

    if add.notesEnabled {
      let destName = multiConfig.activePrimary(for: .notes)?.name ?? "Select destination"
      let nCount = additionalSourcesVerifiedCounts[.appleNotes] ?? 0
      cards.append(
        RelayCardSnapshot(
          id: "apple_notes",
          title: "Apple Notes -> Markdown",
          systemImage: "note.text",
          tint: .yellow,
          destinationSummary: destName,
          state: isRunningAdditionalSources ? .syncing : .running,
          activeOperation: isRunningAdditionalSources ? "Exporting notes..." : nil,
          progressFraction: nil,
          progressSummary: "\(nCount) notes verified",
          throughputSummary: nil,
          errorMessage: nil,
          isPaused: false,
          isBusy: isRunningAdditionalSources,
          editSection: .additionalSources
        )
      )
    }

    if add.contactsSnapshotEnabled {
      let destName =
        multiConfig.activePrimary(for: .contacts)?.name ?? "Select destination"
      let cCount = additionalSourcesVerifiedCounts[.contactsSnapshot] ?? 0
      cards.append(
        RelayCardSnapshot(
          id: "contacts_snapshot",
          title: "Apple Contacts -> Snapshot",
          systemImage: "person.crop.rectangle.stack",
          tint: .mint,
          destinationSummary: destName,
          state: isRunningAdditionalSources ? .syncing : .running,
          activeOperation: isRunningAdditionalSources ? "Snapshotting contacts..." : nil,
          progressFraction: nil,
          progressSummary: "\(cCount) snapshots verified",
          throughputSummary: "Interval: every \(add.contactsSnapshotIntervalHours)h",
          errorMessage: nil,
          isPaused: false,
          isBusy: isRunningAdditionalSources,
          editSection: .additionalSources
        )
      )
    }

    return cards
  }

  func refreshPipelineSnapshots() async {
    guard let supervisor else { return }
    pipelineSnapshots = await supervisor.healthSnapshots()
  }

  func loadRecentChats() async {
    let dbPath = config.messagesDBPath ?? MessageStore.defaultPath
    if let store = try? MessageStore(path: dbPath),
      let chats = try? store.listChats(limit: 40)
    {
      recentChats = chats
    }
  }

  private func ensureServiceForOneOff() async throws -> RelayService {
    if let relayService {
      await relayService.updateConfig(primaryDeliveryConfig)
      return relayService
    }
    let dbPath = config.messagesDBPath ?? MessageStore.defaultPath
    let msgStore = try MessageStore(path: dbPath)
    let rStore = try RelayStore()
    return RelayService(
      messageStore: msgStore,
      relayStore: rStore,
      gmailClient: LiveGmailClient(oauth: oauth),
      peopleClient: LivePeopleClient(oauth: oauth),
      contactsDirectory: primaryContactDirectory,
      config: primaryDeliveryConfig,
      onEvent: { [weak self] event in
        Task { @MainActor in
          self?.appendEvent(event.level, event.summary)
        }
      }
    )
  }

  private func appendEvent(_ level: RelayActivityEvent.Level, _ summary: String) {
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

  private func appendUnifiedEvent(_ event: PipelineEvent) {
    unifiedEvents.insert(event, at: 0)
    if unifiedEvents.count > 300 {
      unifiedEvents.removeLast(unifiedEvents.count - 300)
    }
  }
}
