import RelayCore
import RelayMCP
import RelayReadModel
import SwiftUI

struct SourceSettings: View {
  let source: MCPSource
  @ObservedObject var vm: RelayViewModel
  @ObservedObject var mcpVM: RelayMCPViewModel

  @ObservedObject private var voicemail = VoicemailGmailController.shared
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
          SourceReadinessView(
            mcpVM: mcpVM, relayVM: vm, source: source, remote: true, showsAccessSummary: false)
        }
      }
      if source == .callHistory {
        VoicemailTranscriptionView()
      }
      RelayCard(
        title: "Permissions",
        subtitle:
          "Choose which connections can use \(source.displayName) and what each one can do.",
        systemImage: "person.2", tint: .indigo
      ) {
        if supported {
          SourceDefaultAccess(model: mcpVM, source: source)
          connectionAccess
        } else if mcpVM.policy.local.contains(source) {
          SourceAccessControl(mcpVM: mcpVM, source: source, remote: false)
        }
        if let error = mcpVM.mcpErrorMessage ?? mcpVM.cloudErrorMessage {
          Text(error).foregroundStyle(.orange)
        }
        destinationSettings
      }
    }
    .task(id: source) {
      filter = SourceAssistantFilter()
      await mcpVM.refreshTCCStatuses(from: vm)
      if !Task.isCancelled { await mcpVM.refreshAssistantDirectory() }
    }
    .sheet(
      item: $editing, onDismiss: { mcpVM.localAccessDraft = nil },
      content: { target in
        AssistantEditor(mcpVM: mcpVM, target: target, firstSource: source)
      })
  }

  @ViewBuilder private var destinationSettings: some View {
    if source == .callHistory || !source.isExpanded {
      DisclosureGroup("Destination settings") {
        HStack {
          if [.messages, .contacts, .callHistory].contains(source) {
            NavigationLink("Google accounts", value: EditorTarget(.messagesGmail))
          }
          if source == .immich, let library = vm.multiConfig.assistantImmichDestination {
            NavigationLink("Manage " + library.name, value: EditorTarget(.destinations, library.id))
          }
          if let archive = CopyEndpoint(source: source.rawValue)?.archiveSource {
            NavigationLink("Edit archive flows", value: EditorTarget(archive: archive))
            NavigationLink(
              source == .photos ? "Photos settings and backfill" : "Mac backups",
              value: EditorTarget(source == .photos ? .photosArchive : .additionalSources))
          }
        }
        if source == .messages {
          Text("Each Gmail inbox has its own filters. Messages includes iMessage, SMS and RCS.")
        } else if source == .contacts {
          Text("Google Contacts sync and local backups have separate settings.")
        }
      }.font(.callout)
    }
  }

  @ViewBuilder private var connectionAccess: some View {
    let rows = SourceAssistantRow.rows(
      for: source, policy: mcpVM.policy, detections: mcpVM.harnessDetections,
      grants: mcpVM.grants, deviceID: mcpVM.cloudState.deviceId, now: Date(),
      nickname: { mcpVM.nickname(for: $0) })
    let matches = filter.matches(rows)
    let destinations = SourceDestinationRows.entries(source: source, vm: vm, voicemail: voicemail)
    let copies = destinations.filter { $0.matches(filter) }
    let total = rows.count + destinations.count
    let shown = matches.count + copies.count
    if total > 0 || filter.active {
      Divider()
      HStack {
        TextField("Find a connection", text: $filter.query).textFieldStyle(.roundedBorder)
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
          shown == 0 ? "No matching connections." : "Showing \(shown) of \(total)"
        ).foregroundStyle(.secondary)
        if filter.active {
          Button("Clear filters") { filter = SourceAssistantFilter() }
        }
        Spacer()
        if !rows.isEmpty {
          Text("Assistant reads").foregroundStyle(.secondary)
          SourceAssistantBulkControl(
            mcpVM: mcpVM, source: source, rows: matches, filtered: filter.active)
        }
      }.font(.callout)
      LazyVStack(alignment: .leading, spacing: 10) {
        ForEach(matches) { row in
          assistantButton(row)
        }
        SourceDestinationRows(vm: vm, rows: copies)
      }
    } else {
      Text("No connections yet. Connect an assistant in AI Assistants.")
        .foregroundStyle(.secondary)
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
        Text("Permissions…").foregroundStyle(Color.accentColor)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(busy)
    .accessibilityHint("Edit read access to \(source.displayName) for this assistant")
  }
}
