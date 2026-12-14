import IMsgRelayCore
import RelayCore
import SwiftUI

#if os(macOS)
  import AppKit
#endif

@main
struct IMsgRelayApp: App {
  @StateObject private var vm = RelayViewModel()
  @Environment(\.openWindow) private var openWindow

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

        Divider()

        Button("Quit Mac Relay") {
          Task {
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
      SettingsView(vm: vm)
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
