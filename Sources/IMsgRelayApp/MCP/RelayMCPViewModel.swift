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

struct PendingDeepLinkActivation: Identifiable, Equatable, Sendable {
  let ticket: String
  let url: URL

  var id: String { "\(url.absoluteString)|\(ticket)" }

  var maskedTicketPreview: String {
    guard ticket.count > 8 else { return String(repeating: "•", count: max(4, ticket.count)) }
    let head = ticket.prefix(4)
    let tail = ticket.suffix(4)
    return "\(head)••••\(tail)"
  }
}

extension MCPSource {
  var displayName: String {
    switch self {
    case .messages: return "Messages"
    case .photos: return "Photos"
    case .notes: return "Notes"
    case .voiceMemos: return "Voice Memos"
    case .contacts: return "Contacts"
    case .immich: return "Immich"
    case .safari: return "Safari"
    case .callHistory: return "Call History"
    case .whatsapp: return "WhatsApp"
    case .mail: return "Mail"
    case .podcasts: return "Podcasts"
    case .books: return "Books"
    case .folders: return "Folders and vaults"
    }
  }

  var descriptionText: String {
    switch self {
    case .messages: return "Read conversations available in Messages on this Mac"
    case .photos: return "Apple Photos metadata, GPS, on-device ML/OCR tags, and JPEG previews"
    case .notes: return "Unlocked Apple Notes and their folders"
    case .voiceMemos: return "Voice Memos metadata and available transcripts"
    case .contacts: return "Apple Contacts names, handles, and email addresses"
    case .immich:
      return "Self-hosted Immich library with CLIP smart search, EXIF/GPS, and fast LAN thumbnails"
    case .safari:
      return
        "Selected profiles and browsing categories. Full content adds sanitized destination paths."
    case .callHistory:
      return
        "Selected calls with masked numbers. Full content adds caller details and optional voicemail text. Caller names also need Contacts."
    case .whatsapp:
      return "Eligible desktop chats and participants. Full content adds available message text."
    case .mail:
      return
        "Senders, subjects and dates in chosen mailboxes. Full content adds downloaded message text."
    case .podcasts:
      return
        "Episodes and selected listening activity. Full content can include cached transcripts."
    case .books:
      return
        "Selected titles, authors and annotation types. Full content adds chosen highlights and notes."
    case .folders:
      return
        "File names, types and dates in chosen folders. Full content adds eligible local PDF, Markdown and plain text."
    }
  }

  var systemImage: String {
    switch self {
    case .messages: return "bubble.left.and.bubble.right"
    case .photos: return "photo.on.rectangle"
    case .notes: return "note.text"
    case .voiceMemos: return "waveform"
    case .contacts: return "person.crop.circle"
    case .immich: return "photo.stack"
    case .safari: return "safari"
    case .callHistory: return "phone"
    case .whatsapp: return "message"
    case .mail: return "envelope"
    case .podcasts: return "dot.radiowaves.left.and.right"
    case .books: return "book"
    case .folders: return "folder"
    }
  }

  var tintColor: Color {
    switch self {
    case .messages: return .blue
    case .photos: return .pink
    case .notes: return .orange
    case .voiceMemos: return .red
    case .contacts: return .green
    case .immich: return .indigo
    case .safari: return .blue
    case .callHistory: return .green
    case .whatsapp: return .green
    case .mail: return .blue
    case .podcasts: return .purple
    case .books: return .orange
    case .folders: return .teal
    }
  }

  var permissionRequirementLabel: String {
    switch self {
    case .folders: return "Folder selection"
    case .messages, .notes, .voiceMemos, .safari, .callHistory, .mail, .books, .podcasts, .whatsapp:
      return "Full Disk Access"
    case .photos:
      return "Photos Access"
    case .contacts:
      return "Contacts Access"
    case .immich:
      return "Immich API Destination"
    }
  }
}

extension TCCAuthorizationStatus {
  var displayName: String {
    switch self {
    case .authorized: return "Authorized"
    case .denied: return "Denied"
    case .notDetermined: return "Not Determined"
    case .restricted: return "Restricted"
    }
  }

  var tintColor: Color {
    switch self {
    case .authorized: return .green
    case .denied, .restricted: return .red
    case .notDetermined: return .orange
    }
  }
}

@MainActor
final class RelayMCPViewModel: ObservableObject {
  static let pricingURL = URL(string: "https://mac-relay.com/pricing")!
  static let manageURL = URL(string: "https://mac-relay.com/manage")!
  static let previewDemoLicenseCode = "MRLY-TEST-2026-DEM0-0001"
  static let previewDemoTicket = "demo-ticket"

  // MARK: - Policy & Permissions
  @Published var policy: MCPPolicySnapshot
  @Published var sourceReadiness: [MCPSource: SourceReadiness] = [:]
  @Published var tccStatuses: [MCPSource: TCCAuthorizationStatus] = [:]
  @Published var fullDiskAccessGranted: Bool = false
  @Published var contactsAuthorized: Bool = false
  @Published var photosAuthorization: PhotosAuthorizationState = .notDetermined
  @Published var mcpErrorMessage: String? = nil

  // MARK: - Local Harnesses
  @Published var harnessDetections: [HarnessDetectionResult] = []
  @Published var receiptsByHarness: [HarnessID: HarnessInstallReceipt] = [:]
  @Published var activePlan: HarnessInstallPlan? = nil {
    didSet {
      if activePlan == nil {
        previewAssistantToken = nil
        previewPreimage = nil
      }
    }
  }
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
  @Published var cloudState: CloudStateSnapshot
  @Published var remoteStatus: CloudRemoteStatus? = nil
  @Published var verifiedEntitlement: VerifiedEntitlement? = nil
  @Published var slots: [CloudSlotSummary] = []
  @Published var grants: [CloudAuthorizedGrant] = []
  @Published var activePairingRequest: CloudPairingRequest? = nil
  @Published var pairingSecondsRemaining: Int = 0
  @Published var incomingPairRequest: CloudPairingRequest? = nil
  @Published var incomingPairSecondsRemaining: Int = 0
  @Published var licenseCodeInput: String = ""
  @Published var selectedActivationSlot: Int? = nil
  @Published var isCloudBusy: Bool = false
  @Published var isTunnelConnected: Bool = false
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
    policyStore: MCPPolicyStore = MCPPolicyStore(),
    harnessService: HarnessInstallerService = HarnessInstallerService(),
    receiptStore: HarnessReceiptStore = HarnessReceiptStore(),
    identityStore: DeviceIdentityStore = DeviceIdentityStore(),
    keepAwakeController: KeepAwakeController? = nil,
    cloudClient: (any CloudBridgeClientProtocol)? = nil,
    tccChecker: any TCCAuthorizationChecking = LiveTCCAuthorizationChecker(),
    entitlementVerifier: EntitlementVerifier? = nil,
    userDefaults: UserDefaults = .standard,
    webSocketFactory: any CloudWebSocketFactory = URLSessionCloudWebSocketFactory()
  ) {
    self.policyStore = policyStore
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
        policyStore: policyStore
      )
      socketServer.start()
      self.localMCPSocketServer = socketServer
    }

    if snapshot.deviceId != nil && snapshot.cloudBridgeEnabled && initialEnvironment.isLive {
      Task { [weak self] in
        await self?.refreshCloudStatus()
      }
    }
  }

  deinit {
    localMCPSocketServer?.stop()
    let wsCenter = NSWorkspace.shared.notificationCenter
    for token in observerTokens {
      wsCenter.removeObserver(token)
      NotificationCenter.default.removeObserver(token)
    }
  }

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

  func setPhotoPreviewAllowed(_ allowed: Bool) {
    if allowed && policy.remote.isDisjoint(with: [.photos, .immich]) {
      cloudErrorMessage =
        "Allow Photos or Immich on this Mac and in Cloud Bridge first."
      return
    }
    do {
      let updated = try policyStore.setPhotoPreviewAllowed(allowed)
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
