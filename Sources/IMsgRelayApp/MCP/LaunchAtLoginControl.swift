import AppKit
import IMsgRelayCore
import ServiceManagement
import SwiftUI

struct LaunchAtLoginControl: View {
  @ObservedObject var vm: RelayViewModel
  @State private var check: UUID?
  @State private var registration: LaunchAgentManager.Registration?

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text("Launch at login starts Mac Relay automatically after you sign in to this Mac.")
        .font(.caption).foregroundStyle(.secondary)
      Toggle(
        "Launch Mac Relay at login",
        isOn: Binding(
          get: { vm.launchAgentInstalled },
          set: { enabled in
            vm.setLaunchAtLogin(enabled)
            refresh()
          }))
      Button("Check login registration") { refresh() }
        .controlSize(.small)
      if let registration {
        Text(message(registration)).font(.caption)
        if registration == .requiresApproval || registration == .unverified {
          Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
            .controlSize(.small)
        }
      }
    }
    .onAppear { refresh() }
    .task(id: check) {
      guard let check else { return }
      let result = await Task.detached(priority: .utility) {
        LaunchAgentManager().appRegistration()
      }.value
      guard !Task.isCancelled, self.check == check else { return }
      vm.launchAgentInstalled = result != .off
      registration = result
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
    {
      _ in
      if check != nil { refresh() }
    }
    .onChange(of: vm.launchAgentInstalled) { refresh() }
  }

  private func refresh() {
    registration = nil
    check = UUID()
  }

  private func message(_ state: LaunchAgentManager.Registration) -> String {
    switch state {
    case .off: "No Mac Relay login configuration was found."
    case .enabled:
      "macOS reports that launch at login is enabled. Confirm Mac Relay starts at your next login."
    case .requiresApproval:
      "macOS requires approval. Review Mac Relay in Login Items, then check again."
    case .unverified:
      "A login configuration exists, but macOS registration couldn’t be verified. Review Login Items and check again."
    }
  }
}
