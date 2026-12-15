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

@main
struct IMsgRelayApp: App {
  @StateObject private var vm = RelayViewModel()
  @StateObject private var mcpVM = RelayMCPViewModel()
  @Environment(\.openWindow) private var openWindow

  private let updaterController: SPUStandardUpdaterController?

  init() {
    #if os(macOS)
      if let holdReason = ProcessInfo.processInfo.environment["MACRELAY_C04_HOLD_ASSERTION"],
        !holdReason.isEmpty
      {
        Self.runC04AssertionHoldProcess(reason: holdReason)
      }
      if Bundle.main.bundlePath.hasSuffix(".app") {
        self.updaterController = SPUStandardUpdaterController(
          startingUpdater: true,
          updaterDelegate: nil,
          userDriverDelegate: nil
        )
      } else {
        self.updaterController = nil
      }
    #else
      self.updaterController = nil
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
            ? (vm.isPaused ? "Resume Messages Relay" : "Pause Messages Relay")
            : "Start Messages Relay"
        ) {
          vm.togglePause()
        }
        .disabled(!vm.isSignedIn)

        Button("Sync Contacts Now") {
          vm.runContactsSync(dryRun: false)
        }
        .disabled(!vm.isSignedIn || vm.isSyncingContacts)

        Button("Run Photos Pilot") {
          vm.runPhotosPilot()
        }
        .disabled(
          vm.isRunningPhotosTask || !vm.multiConfig.photos.enabled
            || vm.multiConfig.photos.pilotAlbumName.isEmpty)

        Divider()

        Button("Open Mac Relay…") {
          #if os(macOS)
            NSApp.activate(ignoringOtherApps: true)
          #endif
          openWindow(id: "settings")
        }
        .keyboardShortcut(",", modifiers: .command)

        Button("README & Guide…") {
          #if os(macOS)
            NSApp.activate(ignoringOtherApps: true)
          #endif
          openWindow(id: "readme")
        }

        Button("Open Logs Folder") {
          vm.openLogsFolder()
        }

        Button("Check for Updates…") {
          updaterController?.checkForUpdates(nil)
        }
        .disabled(!(updaterController?.updater.canCheckForUpdates ?? false))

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
    }

    Window("Mac Relay", id: "settings") {
      SettingsView(vm: vm, mcpVM: mcpVM)
        .onOpenURL { url in
          mcpVM.handleIncomingURL(url)
          #if os(macOS)
            NSApp.activate(ignoringOtherApps: true)
          #endif
          openWindow(id: "settings")
        }
    }
    .defaultSize(width: 980, height: 680)

    Window("Mac Relay — README & Guide", id: "readme") {
      ReadmeGuideView(vm: vm)
    }
    .defaultSize(width: 760, height: 640)
  }

  private var statusColor: Color {
    if vm.lastError != nil { return .red }
    if vm.pipelineSnapshots.contains(where: { !$0.state.isHealthy }) { return .orange }
    if vm.isPaused { return .yellow }
    return (vm.isRelayRunning || vm.multiConfig.photos.enabled) ? .green : .gray
  }

  private var menuBarIcon: String {
    if vm.lastError != nil { return "exclamationmark.triangle" }
    if vm.isPaused { return "pause.circle" }
    return "arrow.triangle.2.circlepath.circle"
  }
}
