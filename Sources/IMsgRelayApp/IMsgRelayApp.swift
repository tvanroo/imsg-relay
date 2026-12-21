import IMsgRelayCore
import RelayCore
import RelayMCP
import RelayReadModel
import Sparkle
import SwiftUI

#if os(macOS)
  import AppKit
  import Darwin
#endif

@MainActor
final class AppUpdaterModel: ObservableObject {
  @Published var canCheckForUpdates: Bool = false
  @Published var automaticallyChecksForUpdates: Bool = true
  @Published var automaticallyDownloadsUpdates: Bool = true

  private let channelDelegate = ChannelDelegate()
  @Published private(set) var releaseChannel: ReleaseChannel = .stable

  func setReleaseChannel(_ channel: ReleaseChannel) {
    guard channel != releaseChannel else { return }
    channelDelegate.channel = channel
    releaseChannel = channel
    controller?.updater.resetUpdateCycle()
  }

  private let controller: SPUStandardUpdaterController?
  private var canCheckObservation: NSKeyValueObservation?

  var currentVersionLabel: String {
    let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
    return "v\(short) (\(build))"
  }

  init() {
    releaseChannel = channelDelegate.channel
    #if os(macOS)
      if Bundle.main.bundlePath.hasSuffix(".app") {
        let ctrl = SPUStandardUpdaterController(
          startingUpdater: true,
          updaterDelegate: channelDelegate,
          userDriverDelegate: nil
        )
        ctrl.updater.updateCheckInterval = 3600
        if UserDefaults.standard.object(forKey: "SUAutomaticallyUpdate") == nil {
          ctrl.updater.automaticallyDownloadsUpdates = true
        }
        self.controller = ctrl
        self.canCheckForUpdates = ctrl.updater.canCheckForUpdates
        self.automaticallyChecksForUpdates = ctrl.updater.automaticallyChecksForUpdates
        self.automaticallyDownloadsUpdates = ctrl.updater.automaticallyDownloadsUpdates
        self.canCheckObservation = ctrl.updater.observe(
          \.canCheckForUpdates, options: [.new]
        ) { [weak self] _, change in
          let value = change.newValue ?? false
          Task { @MainActor [weak self] in
            self?.canCheckForUpdates = value
          }
        }
      } else {
        self.controller = nil
      }
    #else
      self.controller = nil
    #endif
  }

  func checkForUpdates() {
    #if os(macOS)
      NSApp.activate(ignoringOtherApps: true)
    #endif
    controller?.checkForUpdates(nil)
  }

  func setAutomaticUpdatesEnabled(_ enabled: Bool) {
    automaticallyChecksForUpdates = enabled
    automaticallyDownloadsUpdates = enabled
    controller?.updater.automaticallyChecksForUpdates = enabled
    controller?.updater.automaticallyDownloadsUpdates = enabled
  }
}

@main
struct IMsgRelayApp: App {
  @NSApplicationDelegateAdaptor(WindowPresence.self) private var presence
  @StateObject private var vm = RelayViewModel()
  @StateObject private var mcpVM = RelayMCPViewModel(pairingPanel: PairingReviewPanel())
  @StateObject private var updater = AppUpdaterModel()
  @Environment(\.openWindow) private var openWindow

  init() {
    #if os(macOS)
      if let holdReason = ProcessInfo.processInfo.environment["MACRELAY_C04_HOLD_ASSERTION"],
        !holdReason.isEmpty
      {
        Self.runC04AssertionHoldProcess(reason: holdReason)
      }
    #endif
  }

  #if os(macOS)
    @MainActor
    private static func runC04AssertionHoldProcess(reason: String) -> Never {
      let provider = SystemPowerAssertionProvider()
      let controller = KeepAwakeController(
        powerProvider: provider,
        optedIn: false,
        reason: reason
      )
      controller.setEntitled(true)
      controller.setTunnelConnected(true)
      controller.setPermissionsHealthy(true)
      controller.setOnACPower(true)
      controller.setOptedIn(true)
      let status = controller.isAssertionActive ? "ASSERTION_READY" : "ASSERTION_INACTIVE"
      fputs("\(status)\n", stdout)
      fflush(stdout)
      Thread.sleep(forTimeInterval: 30)
      controller.teardown()
      exit(0)
    }
  #endif

  var body: some Scene {
    MenuBarExtra {
      VStack(alignment: .leading, spacing: 6) {
        HStack {
          Circle()
            .fill(statusColor)
            .frame(width: 8, height: 8)
          Text("Mac Relay — \(vm.statusMessage)")
            .fontWeight(.semibold)
        }
        if !vm.googleDestinations.isEmpty {
          Text(
            "Additional Google accounts active · \(vm.googleServices.count) of \(vm.googleDestinations.count)"
          )
        }
        if let stats = vm.stats {
          Text("Messages: \(stats.totalRelayedMessages) relayed • \(stats.trackedThreads) threads")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        if let counts = vm.photosCounts {
          Text(
            "Photos: \(counts.verifiedCount) verified • \(counts.pendingCount + counts.discoveredCount) pending"
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }

        Divider()

        Button(
          vm.isRelayRunning
            ? (vm.isPaused ? "Resume Primary Relay" : "Pause Primary Relay")
            : "Start Primary Relay"
        ) {
          vm.togglePause()
        }
        .disabled(vm.startingPrimary || !vm.isSignedIn || !vm.multiConfig.messagesGmailEnabled)

        Button("Sync Primary Contacts Now") {
          vm.runContactsSync(dryRun: false)
        }
        .disabled(
          !vm.isSignedIn || vm.isSyncingContacts || !vm.multiConfig.messagesGmailEnabled
            || !vm.config.enableContactEnrichmentSync)

        Button("Run Photos Pilot") {
          vm.runPhotosPilot()
        }
        .disabled(
          vm.isRunningPhotosTask || !vm.multiConfig.photos.enabled
            || vm.multiConfig.photos.pilotAlbumName.isEmpty)

        Divider()

        Button("Open Mac Relay…") {
          presence.prepareToOpen()
          openWindow(id: "settings")
        }
        .keyboardShortcut(",", modifiers: .command)

        Button("README & Guide…") {
          presence.prepareToOpen()
          openWindow(id: "readme")
        }

        Button("Open Logs Folder") {
          vm.openLogsFolder()
        }

        Button("Check for Updates…") {
          updater.checkForUpdates()
        }
        .disabled(!updater.canCheckForUpdates)

        Divider()

        Button("Quit Mac Relay") {
          Task {
            mcpVM.teardownKeepAwake()
            await vm.stopAllPipelines()
            #if os(macOS)
              NSApplication.shared.terminate(nil)
            #endif
          }
        }
        .keyboardShortcut("q", modifiers: .command)
      }
      .padding(4)
    } label: {
      Image(systemName: menuBarIcon)
        .onAppear {
          PhoneReceiver.shared.start()
          let open = openWindow
          presence.reopen = { open(id: "settings") }
        }
    }

    Window("Mac Relay", id: "settings") {
      SettingsView(vm: vm, mcpVM: mcpVM, updater: updater)
        .background(ManagedRelayWindow(presence: presence))
        .onOpenURL { url in
          mcpVM.handleIncomingURL(url)
          presence.prepareToOpen()
          openWindow(id: "settings")
        }
    }
    // Keep the sidebar toggle in the title bar. A separate toolbar row can intercept Overview clicks.
    .windowToolbarStyle(.unified)
    .windowResizability(.contentMinSize)
    .defaultSize(width: 980, height: 680)

    Window("Mac Relay — README & Guide", id: "readme") {
      ReadmeGuideView(vm: vm)
        .background(ManagedRelayWindow(presence: presence))
    }
    .defaultSize(width: 760, height: 640)
  }

  private var statusColor: Color {
    if vm.lastError != nil { return .red }
    if vm.pipelineSnapshots.contains(where: { !$0.state.isHealthy }) { return .orange }
    if vm.isPaused { return .yellow }
    return (vm.isRelayRunning || !vm.googleServices.isEmpty || vm.multiConfig.photos.enabled)
      ? .green : .gray
  }

  private var menuBarIcon: String {
    if vm.lastError != nil { return "exclamationmark.triangle" }
    if vm.isPaused { return "pause.circle" }
    return "arrow.triangle.2.circlepath.circle"
  }
}
