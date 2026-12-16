import RelayMCP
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
      RelayCard(title: "Check setup", systemImage: "checkmark.circle", tint: .green) {
        Text(source.descriptionText).foregroundStyle(.secondary)
        if source == .folders { FolderAccessView(mcpVM: mcpVM) }
        SourceReadinessView(mcpVM: mcpVM, relayVM: vm, source: source, remote: true)
      }
      if source == .callHistory {
        VoicemailTranscriptionView()
        RelayCard(title: "Saved copies", systemImage: "square.on.square", tint: .blue) {
          Text(
            "Choose a Gmail account separately for voicemail. Copies remain in that mailbox after you delete a voicemail."
          )
          NavigationLink("Google accounts", value: EditorTarget(.messagesGmail))
        }
      } else if !source.isExpanded {
        RelayCard(title: "Saved copies", systemImage: "square.on.square", tint: .blue) {
          if source == .messages || source == .contacts {
            Text(
              source == .messages
                ? """
                Each inbox has its own conversation and attachment settings. \
                All texts in a chosen conversation are eligible, including RCS.
                """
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
      }
      RelayCard(
        title: "Read on demand",
        subtitle: "Turning off access leaves saved copies alone.",
        systemImage: "eye", tint: .indigo
      ) {
        LabeledContent("On this Mac") {
          SourceAccessControl(mcpVM: mcpVM, source: source, remote: false)
        }
        LabeledContent("Cloud Bridge") {
          SourceAccessControl(mcpVM: mcpVM, source: source, remote: true)
        }
        Text(
          source.isExpanded
            ? """
            These limits apply before an assistant’s own selections. \
            Lowering a limit can remove access. Raising it requires a fresh selection.
            """
            : """
            All local clients share this permission. \
            Cloud assistants also need your approval. Turning off local access disables cloud access.
            """
        )
        .foregroundStyle(.secondary)
        ForEach(mcpVM.harnessDetections.filter { $0.status == .configured }, id: \.harness) {
          item in
          NavigationLink(
            item.harness.displayName + " · "
              + (mcpVM.effectiveLocalSources(for: item.harness).contains(source)
                ? "Allowed locally" : "Off locally"),
            value: EditorTarget(.localMCP, item.harness.rawValue))
        }
        ForEach(
          mcpVM.grants.filter {
            $0.requestedSources.contains(source) || $0.sources.contains(source)
          }, id: \.grantId
        ) { grant in
          NavigationLink(
            grant.connectionLabel + " · "
              + (mcpVM.effectiveCloudSources(for: grant).contains(source)
                ? "Allowed remotely" : "Review access"),
            value: EditorTarget(.cloudBridge, grant.grantId))
        }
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
