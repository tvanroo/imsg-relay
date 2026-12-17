import RelayMCP
import SwiftUI

struct LocalSetupButton: View {
  let detection: HarnessDetectionResult
  @ObservedObject var mcpVM: RelayMCPViewModel

  var body: some View {
    let harness = detection.harness
    if detection.status == .configured || detection.status == .availableNotConfigured {
      if mcpVM.policy.usesIndividualLocalAccess {
        if mcpVM.policy.localAssistants[harness.rawValue] == nil
          || mcpVM.localIdentity(for: harness) != nil
        {
          HStack(alignment: .firstTextBaseline, spacing: 10) {
            Button("Copy AI Prompt") { Task { await mcpVM.startLocalSetup(harness) } }
              .accessibilityLabel("Copy AI Prompt for \(harness.displayName)")
            if let pending = mcpVM.pendingLocalSetup[harness] {
              TimelineView(.periodic(from: .now, by: 1)) { update in
                if update.date < pending.expires {
                  VStack(alignment: .leading, spacing: 4) {
                    ClipboardNotice(message: "AI prompt copied to the clipboard")
                    Text(
                      "Reload \(harness.displayName) and paste it there by \(pending.expires, style: .time)."
                    )
                  }
                } else {
                  Text("The setup code expired. Copy a new prompt to try again.")
                }
              }
              .font(.callout).foregroundStyle(.secondary)
              Button("Cancel setup") { mcpVM.cancelLocalSetup(harness) }
            } else {
              Text("Includes a one-time code for this client. Expires in 10 minutes.")
                .font(.caption).foregroundStyle(.secondary)
            }
          }
          .fixedSize(horizontal: false, vertical: true)
          .controlSize(.small)
          .disabled(mcpVM.harnessBusyID != nil)
        }
      } else if detection.status == .configured {
        Text("For Copy AI Prompt, choose Review access → Separate access by assistant.")
          .font(.caption).foregroundStyle(.secondary)
      } else {
        Text(
          "Install gives this client your shared sources. For Copy AI Prompt, first choose "
            + "Review access → Separate access by assistant on a configured client."
        )
        .font(.caption).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      }
    }
  }
}
