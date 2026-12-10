import Foundation
import IMsgCore
import IMsgRelayCore
import SwiftUI

#if os(macOS)
  import AppKit
#endif

@MainActor
final class RelayViewModel: ObservableObject {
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
  @Published var backfillSinceDate: Date = Calendar.current.date(byAdding: .day, value: -14, to: Date()) ?? Date()
  @Published var backfillProgress: BackfillProgress? = nil
  @Published var launchAgentInstalled: Bool = false
  @Published var fullDiskAccessGranted: Bool = false
  @Published var contactsAuthorized: Bool = false
  @Published var indexedContactHandles: Int = 0
  @Published var isRunningSmokeTest: Bool = false
  @Published var smokeTestResult: String? = nil

  private let configStore = RelayConfigStore()
  private let oauth = GoogleOAuthClient()
  private let launchAgent = LaunchAgentManager()
  private let contactsDirectory = AppleContactsDirectory()
  private var relayService: RelayService?
  private var backfillTask: Task<Void, Never>?
  private var workspaceObservers: [NSObjectProtocol] = []
  private var sigtermSource: DispatchSourceSignal?

  init() {
    self.config = (try? configStore.load()) ?? RelayConfig()
    self.launchAgentInstalled = launchAgent.isInstalled()
    setupLifecycleObservers()
    Task {
      await refreshStatus()
      await loadRecentChats()
      if isSignedIn {
        await startRelayIfPossible()
        await checkAndResumeBackfillIfNeeded()
      }
    }
  }

  private func setupLifecycleObservers() {
    #if os(macOS)
      let wsCenter = NSWorkspace.shared.notificationCenter
      let sleepObs = wsCenter.addObserver(
        forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
      ) { [weak self] _ in
        Task { @MainActor in
          self?.handleWillSleep()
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
      workspaceObservers = [sleepObs, wakeObs, termObs]

      // Also catch SIGTERM (e.g. during app updates / pkill / launchctl bootout)
      signal(SIGTERM, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
      source.setEventHandler { [weak self] in
        Task { @MainActor in
          self?.markCleanShutdownSync()
          await self?.stopRelay()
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
  }

  private func handleWillSleep() {
    markCleanShutdownSync()
    if let service = relayService {
      Task { await service.flushAllBatches() }
    }
    appendEvent(.info, "System going to sleep — flushed pending batches & saved checkpoint")
  }

  private func handleDidWake() async {
    if let service = relayService {
      await service.handleSystemWake()
    } else if isSignedIn {
      await startRelayIfPossible()
    }
    if !isBackfilling {
      await checkAndResumeBackfillIfNeeded()
    }
  }

  private func checkAndResumeBackfillIfNeeded() async {
    guard isSignedIn, !isBackfilling else { return }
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
      let msg = "Previous backfill crashed repeatedly — auto-resume paused to prevent a crash loop. Click Run Backfill to retry manually."
      lastError = msg
      appendEvent(.warning, msg)
    }
  }

  func saveConfig() {
    do {
      try configStore.save(config)
      if let relayService {
        let updated = config
        Task { await relayService.updateConfig(updated) }
      }
      appendEvent(.info, "Settings saved")
    } catch {
      lastError = error.localizedDescription
    }
  }

  func saveClientSecret() {
    let secret = clientSecretInput
    Task {
      do {
        try await oauth.saveClientSecret(secret)
        hasStoredClientSecret = await oauth.hasClientSecret()
        clientSecretInput = ""
        appendEvent(.info, hasStoredClientSecret ? "Client secret saved to Keychain" : "Client secret cleared")
      } catch {
        lastError = error.localizedDescription
      }
    }
  }

  func signInWithGoogle() {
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
            clientSecret: secret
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
    Task {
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
    guard !isRelayRunning else { return }
    guard await oauth.isSignedIn() else {
      statusMessage = "Sign in required"
      return
    }
    #if os(macOS)
      let granted = await AppleContactsDirectory.requestAccessIfNeeded()
      contactsAuthorized = granted
      if granted {
        contactsDirectory.reload()
        indexedContactHandles = contactsDirectory.indexedHandleCount
      }
    #endif
    do {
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
        contactsDirectory: contactsDirectory,
        config: config,
        onEvent: { [weak self] event in
          Task { @MainActor in
            self?.appendEvent(event.level, event.summary)
            await self?.refreshStatsOnly()
          }
        }
      )
      self.relayService = service
      await service.start()
      isRelayRunning = true
      isPaused = false
      statusMessage = config.dryRun ? "Running (Dry-Run)" : "Active"
      lastError = nil
    } catch {
      lastError = error.localizedDescription
      statusMessage = "Error (check Full Disk Access)"
      appendEvent(.error, "Could not start relay: \(error.localizedDescription)")
    }
  }

  func stopRelay() async {
    if let service = relayService {
      await service.stop()
    }
    relayService = nil
    isRelayRunning = false
    isPaused = false
    statusMessage = "Stopped"
  }

  func togglePause() {
    guard let service = relayService else {
      Task { await startRelayIfPossible() }
      return
    }
    let nextPaused = !isPaused
    isPaused = nextPaused
    statusMessage = nextPaused ? "Paused" : (config.dryRun ? "Running (Dry-Run)" : "Active")
    Task { await service.setPaused(nextPaused) }
  }

  func runContactsSync(dryRun: Bool) {
    isSyncingContacts = true
    lastError = nil
    Task {
      defer { isSyncingContacts = false }
      do {
        #if os(macOS)
          _ = await AppleContactsDirectory.requestAccessIfNeeded()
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
    guard !isBackfilling else { return }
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
          let granted = await AppleContactsDirectory.requestAccessIfNeeded()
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
        at: RelayPaths.logsDirectory, withIntermediateDirectories: true)
      NSWorkspace.shared.open(RelayPaths.logsDirectory)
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

  func openStateFolder() {
    #if os(macOS)
      try? FileManager.default.createDirectory(
        at: RelayPaths.appSupportDirectory, withIntermediateDirectories: true)
      NSWorkspace.shared.open(RelayPaths.appSupportDirectory)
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
    return "My iMessage and SMS text messages are archived read-only in my Gmail under the `\(label)` label (plus `\(label)/Group` for group chats and `\(label)/SMS` for SMS). Whenever I ask about my texts, messages, or conversations with someone, search my Gmail using `label:\(label)` or `from:email OR to:email` (phone-only contacts use `<digits>@imessage.local`, and long threads roll over into `Part 2`, `Part 3`, etc. with a quoted recap). Never attempt to reply to `@imessage.local` addresses — they are read-only archives."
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
        let granted = await AppleContactsDirectory.requestAccessIfNeeded()
        contactsAuthorized = granted
        if granted {
          contactsDirectory.reload()
          indexedContactHandles = contactsDirectory.indexedHandleCount
          appendEvent(.info, "Apple Contacts authorized (\(indexedContactHandles) handles indexed)")
        } else {
          lastError = "Apple Contacts access denied. Enable iMsg Relay in System Settings -> Privacy & Security -> Contacts."
        }
      #endif
    }
  }

  func refreshStatus() async {
    isSignedIn = await oauth.isSignedIn()
    hasStoredClientSecret = await oauth.hasClientSecret()
    launchAgentInstalled = launchAgent.isInstalled()
    let dbPath = config.messagesDBPath ?? MessageStore.defaultPath
    fullDiskAccessGranted = (try? MessageStore(path: dbPath)) != nil
    contactsAuthorized = AppleContactsDirectory.isAuthorized
    if contactsAuthorized {
      contactsDirectory.reload()
      indexedContactHandles = contactsDirectory.indexedHandleCount
    }
    await refreshStatsOnly()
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

  func runLiveSmokeTest() {
    guard isSignedIn, !isRunningSmokeTest else { return }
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

        let mime1 = Data("""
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

        let mime2 = Data("""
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

  /// Extracts a Google Cloud Console activation URL if present in a 403 SERVICE_DISABLED error.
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
      await relayService.updateConfig(config)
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
      contactsDirectory: contactsDirectory,
      config: config,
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
  }
}
