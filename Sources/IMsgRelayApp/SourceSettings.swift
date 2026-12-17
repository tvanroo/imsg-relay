import RelayCore
import RelayMCP
import RelayReadModel
import SwiftUI

struct SourceSettings: View {
  let source: MCPSource
  @ObservedObject var vm: RelayViewModel
  @ObservedObject var mcpVM: RelayMCPViewModel

  @State private var editing: AssistantTarget?
  @State private var filter = SourceAssistantFilter()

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
    let rows = SourceAssistantRow.rows(
      for: source, policy: mcpVM.policy, detections: mcpVM.harnessDetections,
      grants: mcpVM.grants, deviceID: mcpVM.cloudState.deviceId, now: Date())
    let matches = filter.matches(rows)
    if !rows.isEmpty || filter.active {
      Divider()
      HStack {
        TextField("Find an assistant", text: $filter.query).textFieldStyle(.roundedBorder)
        Picker("Access", selection: $filter.status) {
          Text("All").tag(SourceAssistantRow.Status?.none)
          ForEach(SourceAssistantRow.Status.allCases, id: \.self) { status in
            Text(status.rawValue).tag(Optional(status))
          }
        }
        .pickerStyle(.menu).fixedSize()
      }
      HStack {
        Text(
          matches.isEmpty ? "No matching assistants." : "Showing \(matches.count) of \(rows.count)"
        )
        .foregroundStyle(.secondary)
        if filter.active {
          Button("Clear filters") { filter = SourceAssistantFilter() }
        }
      }.font(.callout)
      LazyVStack(alignment: .leading, spacing: 10) {
        ForEach(matches) { row in
          assistantButton(row)
        }
      }
    }
  }

  private func assistantButton(_ row: SourceAssistantRow) -> some View {
    let busy =
      switch row.connection {
      case .local: mcpVM.harnessBusyID != nil
      case .cloud: mcpVM.isCloudBusy
      }
    return Button {
      switch row.connection {
      case .local(let harness):
        if let identity = mcpVM.beginLocalAccess(for: harness) {
          editing = .local(harness, identity)
        }
      case .cloud(let grant):
        editing = .remote(grant)
      }
    } label: {
      HStack {
        VStack(alignment: .leading, spacing: 3) {
          Text(verbatim: row.name).lineLimit(2).truncationMode(.middle).help(row.name)
          Text(row.detail).font(.callout).foregroundStyle(.secondary)
        }
        Spacer()
        Image(systemName: "chevron.right").foregroundStyle(.secondary).accessibilityHidden(true)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(busy)
    .accessibilityHint("Edit read access to \(source.displayName) for this assistant")
  }
}
