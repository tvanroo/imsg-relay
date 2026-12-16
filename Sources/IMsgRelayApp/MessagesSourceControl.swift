import IMsgRelayCore
import SwiftUI

struct MessagesSourceControl: View {
  @Binding var config: RelayConfig
  var save: () -> Void = {}

  var body: some View {
    Toggle(
      "Messages",
      isOn: Binding(
        get: { config.relayIMessages || config.relaySMS },
        set: { update($0) }
      ))
    if config.hasLimitedTextSelection {
      HStack {
        Text(
          "Existing selection · "
            + (config.relayIMessages
              ? (config.relaySMS ? "iMessage and SMS" : "iMessage only") : "SMS only"))
        Spacer()
        Button("Include all texts") { update(true) }
      }
      Text(
        "Include all texts to keep the conversation together when it switches to RCS. Chat filters still apply."
      )
      .font(.callout).foregroundStyle(.secondary)
    } else {
      Text("Includes iMessage, SMS and RCS in the conversations you choose.")
        .font(.callout).foregroundStyle(.secondary)
    }
  }

  private func update(_ enabled: Bool) {
    var next = config
    next.setMessagesEnabled(enabled)
    config = next
    save()
  }
}
