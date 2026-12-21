import Foundation
import Sparkle
import SwiftUI

enum ReleaseChannel: String, CaseIterable {
  case stable
  case development

  var title: String { self == .stable ? "Stable" : "Development" }
}

final class ChannelDelegate: NSObject, SPUUpdaterDelegate {
  private let defaults: UserDefaults
  private let key = "MacRelayUpdateChannel"

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
  }

  var channel: ReleaseChannel {
    get { defaults.string(forKey: key).flatMap(ReleaseChannel.init(rawValue:)) ?? .stable }
    set { defaults.set(newValue.rawValue, forKey: key) }
  }

  var feed: String? {
    channel == .development
      ? "https://raw.githubusercontent.com/tvanroo/imsg-relay/refs/heads/bark/development-feed/appcast-development.xml"
      : nil
  }

  func feedURLString(for updater: SPUUpdater) -> String? {
    feed
  }

  var allowed: Set<String> { channel == .development ? [ReleaseChannel.development.rawValue] : [] }

  func allowedChannels(for updater: SPUUpdater) -> Set<String> {
    allowed
  }
}

struct UpdateControls: View {
  @ObservedObject var updater: AppUpdaterModel

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text("Mac Relay \(updater.currentVersionLabel)")
          .font(.caption2.monospaced())
          .foregroundStyle(.secondary)
        Spacer()
      }

      Button {
        updater.checkForUpdates()
      } label: {
        Label("Check for Updates", systemImage: "arrow.triangle.2.circlepath")
          .frame(maxWidth: .infinity)
      }
      .buttonStyle(.bordered)
      .controlSize(.small)
      .disabled(!updater.canCheckForUpdates)

      Picker(
        "Updates",
        selection: Binding(
          get: { updater.releaseChannel },
          set: { updater.setReleaseChannel($0) }
        )
      ) {
        ForEach(ReleaseChannel.allCases, id: \.self) { channel in
          Text(channel.title).tag(channel)
        }
      }
      .pickerStyle(.menu)
      .controlSize(.small)
      .font(.caption)
      .help(
        "Development includes early builds. Stable waits for a newer stable version."
      )

      Toggle(
        "Auto-update",
        isOn: Binding(
          get: { updater.automaticallyChecksForUpdates },
          set: { updater.setAutomaticUpdatesEnabled($0) }
        )
      )
      .toggleStyle(.switch)
      .controlSize(.mini)
      .font(.caption)
    }
  }
}
