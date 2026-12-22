import CryptoKit
import Foundation
import IMsgRelayCore
import PhotosRelayCore
import RelayCore
import RelayMCP
import RelayReadModel
import SwiftUI
#if os(macOS)
  import AppKit
#endif

@MainActor
final class RelayMCPViewModel: ObservableObject {
  static let previewDemoLicenseCode = "MRLY-TEST-2026-DEM0-0001"
  static let previewDemoTicket = "demo-ticket"

  // MARK: - Policy & Permissions
  @Published var policy: MCPPolicySnapshot {
    didSet {
      if activePairingRequest?.requestId == "",
        DirectPairingDraft.limitsChanged(from: oldValue, to: policy)
      {
        clearPairingRequest()
      }
      if policy.folderBookmarks != oldValue.folderBookmarks {
        sourceReadiness[.folders] = nil
        tccStatuses[.folders] = nil
      }
      if policy.localAssistants != oldValue.localAssistants
        || policy.usesIndividualLocalAccess != oldValue.usesIndividualLocalAccess
      {
        reconcileAssistantMail()
      }
      if policy != oldValue {
        assistantChecks.removeAll()
        serverProbeResult = nil
      }
    }
  }
  @Published var sourceReadiness: [MCPSource: SourceReadiness] = [:]
  @Published var tccStatuses: [MCPSource: TCCAuthorizationStatus] = [:]
  @Published var fullDiskAccessGranted: Bool = false
  @Published var contactsAuthorized: Bool = false
  @Published var photosAuthorization: PhotosAuthorizationState = .notDetermined
  @Published var mcpErrorMessage: String? = nil

  // MARK: - Local Harnesses
  @Published var harnessDetections: [HarnessDetectionResult] = [] {
    didSet {
      if oldValue != harnessDetections {
        assistantChecks.removeAll()
        reconcileAssistantMail()
      }
    }
  }
  @Published var assistantChecks: [HarnessID: String] = [:]
  @Published var receiptsByHarness: [HarnessID: HarnessInstallReceipt] = [:]
  @Published var activePlan: HarnessInstallPlan? = nil {
    didSet {
      if activePlan == nil {
        previewForPairing = false
        previewAssistantToken = nil
        previewPreimage = nil
      }
    }
  }
  let localPairing = MCPLocalPairing()
  var localClipboard = LocalSetupClipboard.system
  var previewForPairing = false
  @Published var pendingLocalSetup: [HarnessID: PendingLocalSetup] = [:]
  var previewAssistantToken: String?
  var previewPreimage: Data?
  var localAccessDraft: LocalAccessDraft?
  @Published var activePlanReplaceConflicting: Bool = false
  @Published var harnessBusyID: HarnessID? = nil
  @Published var harnessMessages: [HarnessID: String] = [:]
  @Published var serverProbeResult: HarnessMCPProbeResult? = nil
  @Published var isProbingServer: Bool = false
  @Published var isRefreshingHarnesses: Bool = false

  // MARK: - Cloud Bridge & Keep Awake
  @Published var cloudBridgeEnvironment: CloudBridgeEnvironment
  @Published var customEndpointURLInput: String
  @Published var cloudState: CloudStateSnapshot {
    didSet {
      if oldValue.deviceId != cloudState.deviceId
        || oldValue.cloudBridgeEnabled != cloudState.cloudBridgeEnabled
        || oldValue.selectedSlot != cloudState.selectedSlot
      {
        reconcileAssistantMail()
      }
    }
  }
  @Published var remoteStatus: CloudRemoteStatus? = nil
  @Published var verifiedEntitlement: VerifiedEntitlement? = nil
  @Published var slots: [CloudSlotSummary] = []
  @Published var grants: [CloudAuthorizedGrant] = [] {
    didSet {
      cloudStatusRequest = nil
      if oldValue != grants {
        grantGeneration = UUID()
        scheduleGrantExpiry()
        reconcileAssistantMail()
      }
    }
  }
  // Saving access and revoking a client do not increment the license epoch.
  var cloudStatusRequest: UUID?
  var grantGeneration = UUID()
  var grantExpiryTask: Task<Void, Never>?
  @Published var activePairingRequest: CloudPairingRequest? = nil
  @Published var pairingSecondsRemaining: Int = 0
  let pairingPanel: PairingReviewPanel?
  let setupWatcher = SetupWatcher()
  @Published var pairingSelection = PairingSelection()
  var pairingResourcesTask: Task<Void, Never>?
  var nextPairingDraft: BrowserPairingDraft?
  @Published var partialPairing: PartialPairing?
  @Published var pairingNickname = ""
  var choosingAssistant = false
  @Published var incomingReview: PairingReview?
  @Published var browserHandoff: PairingReview?
  var browserHandoffTask: Task<Void, Never>?
  var initialPairingGrants: Set<String> = []
  @Published var incomingPairSecondsRemaining: Int = 0
  @Published var licenseCodeInput: String = ""
  @Published var selectedActivationSlot: Int? = nil
  @Published var isCloudBusy: Bool = false
  @Published var isEndingTrial = false
  @Published var trialEndIssue: String?
  var activatingCloud = false
  @Published var isTunnelConnected: Bool = false {
    didSet {
      if oldValue != isTunnelConnected {
        mailCloudConfirmed = false
        reconcileAssistantMail()
      }
    }
  }
  @Published var tunnelState: CloudTunnelConnectionState = .disconnected
  @Published var isUsingMockCloudClient: Bool
  @Published var cloudStatusMessage: String? = nil
  @Published var cloudAccessSync: CloudAccessSync = .idle
  var cloudAccessAttempt: UUID?
  @Published var cloudErrorMessage: String? = nil
  @Published var keepAwakeState: KeepAwakeState

  // MARK: - Deep Link & Onboarding
  @Published var pendingDeepLinkTicket: String? = nil
  @Published var pendingDeepLinkURL: URL? = nil
  @Published var pendingDeepLinkActivation: PendingDeepLinkActivation? = nil
  @Published var shouldShowOnboarding: Bool

  // MARK: - Assistant messaging
  let assistantMail: AssistantMailStore?
  let mailDefaults: UserDefaults?
  @Published var mailSettings = AssistantMailSettings()
  @Published var mailBusy = false
  @Published var mailIssue: String?
  var mailUpdate: Task<Void, Never>?
  var mailGeneration = UUID()
  var mailReady = false
  var mailCloudConfirmed = false
  var mailGrantExpiry: Task<Void, Never>?
  var mailGrantCheck: Task<Void, Never>?

  // MARK: - Services
  weak var setupRelayVM: RelayViewModel?
  let policyStore: MCPPolicyStore
  let harnessService: HarnessInstallerService
  let receiptStore: HarnessReceiptStore
  let identityStore: DeviceIdentityStore
  let keepAwakeController: KeepAwakeController
  let environmentStore: CloudBridgeEnvironmentStore
  let webSocketFactory: any CloudWebSocketFactory
  let injectedCloudClient: (any CloudBridgeClientProtocol)?
  let injectedEntitlementVerifier: EntitlementVerifier?
  let mockCloudClient: MockCloudBridgeClient
  let tccChecker: any TCCAuthorizationChecking
  var cloudClient: any CloudBridgeClientProtocol
  var entitlementVerifier: EntitlementVerifier

  var cloudTunnel: CloudTunnelClient?
  private var safariIndexTask: Task<Void, Never>?
  nonisolated(unsafe) var localMCPSocketServer: MCPLocalSocketServer?
  var activeTunnelID: UUID?
  var activeTunnelEndpointURL: URL?
  var tunnelLifecycleTask: Task<Void, Never>? = nil
  var pairingCountdownTask: Task<Void, Never>? = nil
  var incomingPairCountdownTask: Task<Void, Never>? = nil
  var trialExpiryTask: Task<Void, Never>? = nil
  var isSystemSleeping: Bool = false

  var activeTrialExpiresAt: Date? {
    guard let epoch = cloudState.trialExpiresAtEpoch else { return nil }
    return Date(timeIntervalSince1970: TimeInterval(epoch))
  }

  var isCloudTrialActive: Bool {
    guard let expires = activeTrialExpiresAt else { return false }
    return expires > Date()
  }
  var isTornDown: Bool = false
  nonisolated(unsafe) private var observerTokens: [NSObjectProtocol] = []

  init(
    policyStore: MCPPolicyStore = .appStore(),
    harnessService: HarnessInstallerService = HarnessInstallerService(),
    receiptStore: HarnessReceiptStore = HarnessReceiptStore(),
    identityStore: DeviceIdentityStore = DeviceIdentityStore(),
    keepAwakeController: KeepAwakeController? = nil,
    cloudClient: (any CloudBridgeClientProtocol)? = nil,
    tccChecker: any TCCAuthorizationChecking = LiveTCCAuthorizationChecker(),
    entitlementVerifier: EntitlementVerifier? = nil,
    userDefaults: UserDefaults = .standard,
    mailStore: AssistantMailStore? = nil,
    pairingPanel: PairingReviewPanel? = nil,
    webSocketFactory: any CloudWebSocketFactory = URLSessionCloudWebSocketFactory()
  ) {
    self.pairingPanel = pairingPanel
    self.policyStore = policyStore
    let liveMail = policyStore.fileURL == RelayCorePaths.mcpPolicyFile && cloudClient == nil
    self.mailDefaults = liveMail || mailStore != nil ? userDefaults : nil
    self.assistantMail =
      liveMail
      ? try? AssistantMailStore(
        directory: RelayCorePaths.appSupportDirectory.appendingPathComponent("AssistantMail"),
        startsSuspended: true) : mailStore
    self.harnessService = harnessService
    self.receiptStore = receiptStore
    self.identityStore = identityStore
    self.tccChecker = tccChecker
    self.webSocketFactory = webSocketFactory
    self.injectedCloudClient = cloudClient
    self.injectedEntitlementVerifier = entitlementVerifier

    let envStore = CloudBridgeEnvironmentStore(defaults: userDefaults)
    self.environmentStore = envStore
    let savedEnvironment = envStore.loadEnvironment()
    let savedCustomEndpoint = envStore.loadCustomEndpointOverride()
    let initialEnvironment: CloudBridgeEnvironment =
      cloudClient is MockCloudBridgeClient ? .localPreview : savedEnvironment
    self.cloudBridgeEnvironment = initialEnvironment
    self.customEndpointURLInput = savedCustomEndpoint

    let demoCode = try? CrockfordLicenseCode(parsing: Self.previewDemoLicenseCode)
    let mock = MockCloudBridgeClient(
      validCodes: demoCode.map { [$0] } ?? [],
      validTickets: [Self.previewDemoTicket, "preview-ticket"]
    )
    self.mockCloudClient = mock

    let stack = Self.makeClientStack(
      environment: initialEnvironment,
      customOverride: savedCustomEndpoint,
      environmentStore: envStore,
      identityStore: identityStore,
      mockCloudClient: mock,
      injectedCloudClient: cloudClient,
      injectedEntitlementVerifier: entitlementVerifier
    )
    self.cloudClient = stack.client
    self.entitlementVerifier = stack.verifier
    self.isUsingMockCloudClient = stack.isMock

    let snapshot = identityStore.snapshot()
    let awake = keepAwakeController ?? KeepAwakeController(optedIn: snapshot.keepAwakeOnAC)
    self.keepAwakeController = awake
    self.keepAwakeState = awake.state
    self.policy = policyStore.snapshot()
    self.cloudState = snapshot
    self.shouldShowOnboarding = OnboardingEligibility.shouldShowOnboarding()

    setupObservers()

    if policyStore.fileURL == RelayCorePaths.mcpPolicyFile {
      let localService = LiveReadModelService.makeLive(policyStore: policyStore)
      let socketServer = MCPLocalSocketServer(
        socketURL: RelayCorePaths.mcpLocalSocket,
        service: localService,
        policyStore: policyStore, assistantMail: assistantMail, localPairing: localPairing
      )
      prepareAssistantMail()
      socketServer.start()
      self.localMCPSocketServer = socketServer
      safariIndexTask = Task.detached(priority: .utility) {
        await LiveScopedReaders.maintainSafariIndex(policyStore: policyStore)
      }
    }

    if snapshot.trialExpiresAtEpoch != nil { scheduleTrialExpiryWatchdog() }
    if snapshot.deviceId != nil && (snapshot.cloudBridgeEnabled || snapshot.trialEndPending)
      && initialEnvironment.isLive
    {
      Task { [weak self] in
        await self?.refreshCloudStatus()
      }
    }
  }

  deinit {
    browserHandoffTask?.cancel()
    mailGrantCheck?.cancel()
    mailGrantExpiry?.cancel()
    grantExpiryTask?.cancel()
    trialExpiryTask?.cancel()
    safariIndexTask?.cancel()
    localMCPSocketServer?.stop()
    let wsCenter = NSWorkspace.shared.notificationCenter
    for token in observerTokens {
      wsCenter.removeObserver(token)
      NotificationCenter.default.removeObserver(token)
    }
  }
}

extension RelayMCPViewModel {
  func refreshAll(from relayVM: RelayViewModel? = nil) async {
    if let relayVM { setupRelayVM = relayVM }
    policy = policyStore.reload()
    await pushPolicyVersionToTunnel(policy.policyVersion)
    await refreshTCCStatuses(from: relayVM)
    await refreshHarnesses()
    await refreshCloudStatus()
    refreshKeepAwakeConditions()
  }

  func refreshTCCStatuses(from relayVM: RelayViewModel? = nil) async {
    let folders = SourceCheckContext(.folders, in: self)
    var updated: [MCPSource: TCCAuthorizationStatus] = [:]
    for source in MCPSource.allCases where !source.isExpanded || policy.local.contains(source) {
      if source == .folders {
        let roots = policy.folderBookmarks
        let selection = MCPResourceSelection(resourceIDs: Set(roots.keys), bookmarks: roots)
        updated[source] =
          roots.isEmpty
          ? .notDetermined
          : await LiveScopedReaders.make()[source]?.status(for: selection)
      } else {
        updated[source] = await tccChecker.status(for: source)
      }
    }
    // A folder edit or a more recent setup check supersedes this background refresh.
    if folders != SourceCheckContext(.folders, in: self) {
      updated[.folders] = tccStatuses[.folders]
    }
    sourceReadiness = sourceReadiness.filter { updated[$0.key] == tccStatuses[$0.key] }
    tccStatuses = updated
    if let relayVM {
      syncPermissions(from: relayVM)
    } else {
      fullDiskAccessGranted = updated[.messages] == .authorized
      contactsAuthorized = updated[.contacts] == .authorized
    }
    refreshKeepAwakeConditions()
  }

  func syncPermissions(from relayVM: RelayViewModel) {
    fullDiskAccessGranted = relayVM.fullDiskAccessGranted
    contactsAuthorized = relayVM.contactsAuthorized
    photosAuthorization = relayVM.photosAuthorization
    if relayVM.fullDiskAccessGranted {
      tccStatuses[.messages] = .authorized
    }
    if relayVM.contactsAuthorized {
      tccStatuses[.contacts] = .authorized
    }
    if relayVM.photosAuthorization.canReadAssets {
      tccStatuses[.photos] = .authorized
    }
    refreshKeepAwakeConditions()
  }

  func setLocalSource(_ source: MCPSource, enabled: Bool) {
    do {
      let updated = try policyStore.update { snapshot in
        if enabled { snapshot.local.insert(source) } else { snapshot.local.remove(source) }
        if snapshot.local.isDisjoint(with: [.photos, .immich]) {
          snapshot.photoPreviewAllowed = false
        }
      }
      policy = updated
      mcpErrorMessage = nil
      refreshKeepAwakeConditions()
      Task {
        await pushPolicyVersionToTunnel(policy.policyVersion)
        await syncRemotePolicyIfBound()
      }
    } catch {
      mcpErrorMessage = error.localizedDescription
    }
  }

  func setRemoteSource(_ source: MCPSource, enabled: Bool) {
    guard !trialShutdownRequired else { return }
    guard !enabled || policy.local.contains(source) else {
      cloudErrorMessage =
        "Approve \(source.displayName) locally in Local MCP before enabling it in Cloud Bridge."
      return
    }
    do {
      let updated = try policyStore.setRemoteEnabled(source, enabled: enabled)
      policy = updated
      cloudErrorMessage = nil
      refreshKeepAwakeConditions()
      Task {
        await pushPolicyVersionToTunnel(policy.policyVersion)
        await syncRemotePolicyIfBound()
      }
    } catch {
      cloudErrorMessage = error.localizedDescription
    }
  }

  func disableSharedPreviews() {
    do {
      policy = try policyStore.update { $0.disableSharedPreviews() }
      mcpErrorMessage = nil
      Task {
        await pushPolicyVersionToTunnel(policy.policyVersion)
        await syncRemotePolicyIfBound()
      }
    } catch {
      policy = policyStore.reload()
      mcpErrorMessage =
        "Couldn’t turn off shared previews. Check the current settings and try again."
    }
  }

  func setPhotoPreviewAllowed(_ allowed: Bool) {
    guard !trialShutdownRequired else { return }
    if allowed && policy.remote.isDisjoint(with: [.photos, .immich]) {
      cloudErrorMessage =
        "Allow Photos or Immich on this Mac and in Cloud Bridge first."
      return
    }
    do {
      let updated = try policyStore.setRemotePreviewAllowed(allowed)
      policy = updated
      cloudErrorMessage = nil
      Task {
        await pushPolicyVersionToTunnel(policy.policyVersion)
        await syncRemotePolicyIfBound()
      }
    } catch {
      cloudErrorMessage = error.localizedDescription
    }
  }

  func completeOnboarding() {
    try? OnboardingEligibility.markCompleted()
    shouldShowOnboarding = false
  }

  func skipOnboarding() {
    try? OnboardingEligibility.markCompleted()
    shouldShowOnboarding = false
  }

  func openExternalURL(_ url: URL) {
    #if os(macOS)
      NSWorkspace.shared.open(url)
    #endif
  }

  private func setupObservers() {
    #if os(macOS)
      let wsCenter = NSWorkspace.shared.notificationCenter
      let sleepToken = wsCenter.addObserver(
        forName: NSWorkspace.willSleepNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        Task { @MainActor in
          self?.handleWillSleep()
        }
      }
      let wakeToken = wsCenter.addObserver(
        forName: NSWorkspace.didWakeNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        Task { @MainActor in
          self?.handleDidWake()
        }
      }
      let termToken = NotificationCenter.default.addObserver(
        forName: NSApplication.willTerminateNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        Task { @MainActor in
          self?.teardownKeepAwake()
        }
      }
      observerTokens = [sleepToken, wakeToken, termToken]
    #endif
  }
}
