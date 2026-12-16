import RelayReadModel
import SwiftUI

struct SourceSettings: View {
  let source: MCPSource
  @ObservedObject var vm: RelayViewModel
  @ObservedObject var mcpVM: RelayMCPViewModel

  var body: some View {
    RelayPageContainer {
      RelayPageHeader(
        title: source.displayName,
        subtitle: "Choose where copies go and how assistants can read this source.")
      RelayCard(title: "Saved copies", systemImage: "square.on.square", tint: .blue) {
        if source == .messages || source == .contacts {
          Text(
            source == .messages
              ? "Each inbox has its own conversation and attachment settings. All texts in a chosen conversation are eligible, including RCS."
              : "Google Contacts sync is separate from chat selection and local backups.")
          NavigationLink("Google accounts", value: EditorTarget(.messagesGmail))
        }
        if source == .immich {
          if let destination = vm.multiConfig.assistantImmichDestination {
            NavigationLink(
              "Manage " + destination.name, value: EditorTarget(.destinations, destination.id))
          }
        } else if source != .messages {
          NavigationLink(
            source == .photos ? "Photos settings and backfill" : "Mac backups",
            value: EditorTarget(source == .photos ? .photosArchive : .additionalSources))
          NavigationLink("Edit archive flows", value: EditorTarget(.archiveFlows))
        }
      }
      RelayCard(
        title: "Read on demand",
        subtitle:
          "These controls apply to all connected assistants. They do not change copies in Gmail or storage.",
        systemImage: "eye", tint: .indigo
      ) {
        Text("Allow local assistants to read").font(.headline)
        LocalSourceRow(source: source, vm: vm, mcpVM: mcpVM)
        Toggle(
          "Allow authorized cloud assistants to read",
          isOn: Binding(
            get: { mcpVM.policy.remote.contains(source) },
            set: { mcpVM.setRemoteSource(source, enabled: $0) })
        )
        .toggleStyle(.switch).disabled(!mcpVM.policy.local.contains(source))
        Text(
          "Turning off local access also turns off cloud access. Each cloud assistant must have permission for this source."
        )
        .foregroundStyle(.secondary)
        if let error = mcpVM.mcpErrorMessage ?? mcpVM.cloudErrorMessage {
          Text(error).foregroundStyle(.orange)
        }
        HStack {
          NavigationLink("Local assistants", value: EditorTarget(.localMCP))
          NavigationLink("Cloud assistants", value: EditorTarget(.cloudBridge))
        }
      }
    }
    .task { await mcpVM.refreshTCCStatuses(from: vm) }
  }
}
