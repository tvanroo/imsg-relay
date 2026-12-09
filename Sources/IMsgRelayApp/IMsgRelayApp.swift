import IMsgRelayCore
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
          Text("iMsg Relay — \(vm.statusMessage)")
            .fontWeight(.semibold)
        }
        if let stats = vm.stats {
          Text("\(stats.totalRelayedMessages) messages • \(stats.trackedThreads) threads")
            .font(.caption)
            .foregroundStyle(.secondary)
        }

        Divider()

        Button(vm.isRelayRunning ? (vm.isPaused ? "Resume Relay" : "Pause Relay") : "Start Relay") {
          vm.togglePause()
        }
        .disabled(!vm.isSignedIn)

        Button("Sync Contacts Now") {
          vm.runContactsSync(dryRun: false)
        }
        .disabled(!vm.isSignedIn || vm.isSyncingContacts)

        Divider()

        Button("Open Settings…") {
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

        Button("Quit iMsg Relay") {
          Task {
            await vm.stopRelay()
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

    Window("iMsg Relay Settings", id: "settings") {
      SettingsView(vm: vm)
    }
    .defaultSize(width: 720, height: 560)

    Window("iMsg Relay — README & Guide", id: "readme") {
      ReadmeGuideView(vm: vm)
    }
    .defaultSize(width: 700, height: 600)
  }

  private var statusColor: Color {
    if vm.lastError != nil { return .red }
    if !vm.isSignedIn { return .orange }
    if vm.isPaused { return .yellow }
    return vm.isRelayRunning ? .green : .gray
  }

  private var menuBarIcon: String {
    if vm.lastError != nil { return "exclamationmark.bubble" }
    if !vm.isSignedIn { return "bubble.left.and.exclamationmark.bubble.right" }
    return vm.isPaused ? "pause.circle" : "bubble.left.and.text.bubble.right"
  }
}
