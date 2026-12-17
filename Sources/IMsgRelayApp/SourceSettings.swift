import RelayCore
import RelayMCP
import RelayReadModel
import SwiftUI

struct SourceSettings: View {
  let source: MCPSource
  @ObservedObject var vm: RelayViewModel
  @ObservedObject var mcpVM: RelayMCPViewModel

  @State private var editing: AssistantTarget?

  var body: some View {
    RelayPageContainer {
      RelayPageHeader(
        title: source.displayName,
        subtitle: LiveScopedReaders.isSupportedInBuild(source)
          ? "Choose where copies go and how assistants can read this source."
          : "Unavailable in this version")
      let supported = LiveScopedReaders.isSupportedInBuild(source)
      RelayCard(
        title: supported ? "Check setup" : "Availability",
        systemImage: supported ? "checkmark.circle" : "info.circle",
        tint: supported ? .green : .secondary
      ) {
        Text(source.descriptionText).foregroundStyle(.secondary)
        if source == .folders { FolderAccessView(mcpVM: mcpVM) }
        if LiveScopedReaders.isSupportedInBuild(source) {
          SourceReadinessView(mcpVM: mcpVM, relayVM: vm, source: source, remote: true)
        }
      }
      if source == .callHistory {
        VoicemailTranscriptionView()
        RelayCard(title: "Saved copies", systemImage: "square.on.square", tint: .blue) {
          Text("Choose which Gmail accounts receive voicemail.")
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
            if let archive = CopyEndpoint(source: source.rawValue)?.archiveSource {
              NavigationLink("Edit archive flows", value: EditorTarget(archive: archive))
            }
          }
        }
      }
      RelayCard(
        title: "Assistant access · Read only",
        subtitle:
          "Assistants can’t send, edit or delete through this connection. Saved copies are separate.",
        systemImage: "eye", tint: .indigo
      ) {
        LabeledContent("On this Mac") {
          SourceAccessControl(mcpVM: mcpVM, source: source, remote: false)
        }
        LabeledContent("Cloud Bridge") {
          SourceAccessControl(mcpVM: mcpVM, source: source, remote: true)
        }
        if LiveScopedReaders.isSupportedInBuild(source) {
          Text(
            source.isExpanded || mcpVM.policy.usesIndividualLocalAccess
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
          assistantAccess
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
    .sheet(
      item: $editing, onDismiss: { mcpVM.localAccessDraft = nil },
      content: { target in
        AssistantEditor(mcpVM: mcpVM, target: target, firstSource: source)
      })
  }

  @ViewBuilder private var assistantAccess: some View {
    ForEach(mcpVM.harnessDetections.filter { $0.status == .configured }, id: \.harness) { item in
      let harness = item.harness
      let allowed = mcpVM.effectiveLocalSources(for: harness).contains(source)
      let title = harness.displayName + (allowed ? " · Allowed locally" : " · Off locally")
      Button(title) {
        if let identity = mcpVM.beginLocalAccess(for: harness) {
          editing = .local(harness, identity)
        }
      }
      .disabled(mcpVM.harnessBusyID != nil)
      .accessibilityHint("Edit read access to \(source.displayName) for this assistant")
    }
    let now = Date()
    let grants = mcpVM.grants.filter {
      $0.canReview(source, on: mcpVM.cloudState.deviceId, at: now)
    }
    ForEach(grants, id: \.grantId) { grant in
      let allowed = mcpVM.effectiveCloudSources(for: grant).contains(source)
      let status = allowed ? "Allowed remotely" : grant.pendingApproval ? "Pending" : "Off remotely"
      Button(grant.connectionLabel + " · " + status) {
        editing = .remote(grant)
      }
      .disabled(mcpVM.isCloudBusy)
      .accessibilityHint("Edit \(source.displayName) access for this assistant")
    }
  }
}
