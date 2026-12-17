import SwiftUI

/// Shared by Overview, Google accounts and individual account details.
enum GoogleSync {
  static let title = "Google sync for all accounts"
  static let offBadge = "Google sync off"
  static let recovery = "Turn on “\(title)” in Google accounts or Overview."

  static func detail(enabled: Bool) -> String {
    if enabled {
      return "Turn off to pause Messages, voicemail and Contacts across all Google accounts."
    }
    return "Only enabled Messages, voicemail and Contacts flows will resume. "
      + "Mac Relay catches up on missed messages using your current filters. Paused flows stay paused."
  }

  static func accountBadge(connected: Bool, enabled: Bool, syncing: Bool) -> String {
    guard connected else { return "Sign in required" }
    guard enabled else { return "Off" }
    return syncing ? "Enabled" : offBadge
  }
}

struct GoogleSyncControl: View {
  @ObservedObject var vm: RelayViewModel

  private var busy: Bool {
    vm.changingGoogleSwitch || vm.googleBusy || vm.isAuthenticating || vm.isRunningSmokeTest
      || vm.isSyncingContacts
  }

  var body: some View {
    let detail = GoogleSync.detail(enabled: vm.multiConfig.messagesGmailEnabled)
    VStack(alignment: .leading, spacing: 5) {
      Toggle(
        isOn: Binding(
          get: { vm.multiConfig.messagesGmailEnabled },
          set: { enabled in
            guard !busy, enabled != vm.multiConfig.messagesGmailEnabled else { return }
            vm.multiConfig.messagesGmailEnabled = enabled
            vm.googleRelaySwitchChanged()
          })
      ) {
        Text(GoogleSync.title)
          .font(.headline)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      .toggleStyle(.switch)
      .disabled(busy)
      Text(detail)
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }
}
