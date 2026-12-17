import SwiftUI

struct CloudDeepLinkConfirmSheet: View {
  let pending: PendingDeepLinkActivation
  @ObservedObject var mcpVM: RelayMCPViewModel
  @State private var chosenSlot: Int? = nil

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 10) {
        RelayIconBadge(systemImage: "lock.icloud", tint: .blue, size: 34)
        VStack(alignment: .leading, spacing: 2) {
          Text("Confirm Cloud Activation")
            .font(.headline)
          Text(
            "Review this activation request before binding this Mac to your Cloud Bridge account."
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }
      }

      VStack(alignment: .leading, spacing: 6) {
        Text("Activation Ticket: \(pending.maskedTicketPreview)")
          .font(.caption.monospaced())
        Text("Source URL: \(pending.url.scheme ?? "mac-relay")://\(pending.url.host ?? "activate")")
          .font(.caption)
          .foregroundStyle(.secondary)
        Text("No local or remote MCP sources will be enabled automatically.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      .padding(10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))

      if mcpVM.trialShutdownRequired {
        Text("Cancel and finish ending the test drive in Cloud Bridge before activating this Mac.")
          .font(.callout)
          .fixedSize(horizontal: false, vertical: true)
      }

      Picker("Target Slot", selection: $chosenSlot) {
        Text("First Open Slot").tag(Int?.none)
        ForEach(1...3, id: \.self) { slot in
          Text("Slot \(slot)").tag(Int?.some(slot))
        }
      }
      .frame(width: 220)

      HStack {
        Button("Cancel") {
          mcpVM.cancelPendingDeepLinkActivation()
        }
        Spacer()
        Button(mcpVM.isCloudBusy ? "Activating…" : "Confirm Activation") {
          Task {
            await mcpVM.confirmPendingDeepLinkActivation(slot: chosenSlot)
          }
        }
        .buttonStyle(.borderedProminent)
        .disabled(mcpVM.isCloudBusy || mcpVM.trialShutdownRequired)
      }
    }
    .padding(20)
    .frame(width: 480)
  }
}
