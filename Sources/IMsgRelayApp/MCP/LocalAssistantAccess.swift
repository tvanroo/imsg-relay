import RelayMCP
import RelayReadModel
import SwiftUI

struct LocalAssistantAccess: View {
  let detection: HarnessDetectionResult
  @ObservedObject var mcpVM: RelayMCPViewModel
  var showLegacyMenu = true
  @State private var editing: AssistantTarget?

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(readSummary).font(.callout).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      localAccess
    }
  }

  private var readSummary: String {
    let identified = mcpVM.localIdentity(for: detection.harness) != nil
    if mcpVM.policy.usesIndividualLocalAccess && !identified {
      return "Access is off. Choose Review access to reconnect this assistant."
    }
    let sources = mcpVM.effectiveLocalSources(for: detection.harness)
    guard !sources.isEmpty else { return "No read access. Choose Review access to allow sources." }
    let shared = !mcpVM.policy.usesIndividualLocalAccess
    let names = MCPSource.allCases.filter(sources.contains).map {
      shared && !$0.isExpanded ? $0.displayName + " (shared)" : $0.displayName
    }
    return "Read only · " + names.joined(separator: ", ")
  }

  private var localAccess: some View {
    HStack {
      Button("Review access…") {
        if let identity = mcpVM.beginLocalAccess(for: detection.harness) {
          editing = .local(detection.harness, identity)
        }
      }
      .accessibilityLabel("Review access for \(detection.harness.displayName)")
      if mcpVM.localIdentity(for: detection.harness) != nil {
        Button("Check access") { Task { await mcpVM.probeAssistant(detection.harness) } }
        if showLegacyMenu && !mcpVM.policy.usesIndividualLocalAccess {
          Menu("More") {
            Button("Use shared sources only…") {
              Task { await mcpVM.previewInstall(for: detection.harness) }
            }
          }.fixedSize()
        }
      }
    }
    .controlSize(.small).disabled(mcpVM.harnessBusyID != nil)
    .sheet(
      item: $editing, onDismiss: { mcpVM.localAccessDraft = nil },
      content: { target in
        AssistantEditor(mcpVM: mcpVM, target: target)
      })
  }
}
