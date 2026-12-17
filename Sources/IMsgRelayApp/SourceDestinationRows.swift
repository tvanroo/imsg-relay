import IMsgRelayCore
import RelayCore
import RelayReadModel
import SwiftUI

/// Outgoing, named destinations only. Showing a copy alongside a reader must never
/// turn a reverse import into an export or make it eligible for a bulk read grant.
struct SourceDestinationRow: Identifiable {
  let id: CopyRoute
  let name: String
  let detail: String
  let target: EditorTarget
  let status: SourceAssistantRow.Status

  init?(
    _ choice: RouteChoice, from endpoint: CopyEndpoint, name: String, paused: Bool = false,
    voicemailStatus: VoicemailFlowStatus? = nil
  ) {
    guard choice.id.from == endpoint, let action = choice.id.action else { return nil }
    let purpose =
      switch action {
      case .messageArchive: "Gmail copies"
      case .voicemailArchive: "Voicemail copies in Gmail"
      case .contactSync: "Update Google Contacts"
      case .fileBackup: "File backup"
      case .photoBackup: "Photo backup"
      case .manualImport: "Import into Apple Photos"
      }
    let state: String
    if !choice.configured {
      status = .off
      state = "Off"
    } else if choice.paused || paused {
      status = .review
      state = "Paused"
    } else if !choice.blockers.isEmpty {
      status = .review
      state = "Check setup"
    } else if let voicemailStatus {
      status = voicemailStatus.guidance == nil ? .allowed : .review
      state = voicemailStatus.badge
    } else {
      status = .allowed
      state = choice.summary
    }
    self.id = choice.id
    self.name = name
    self.target = choice.target
    self.detail = [purpose, state, choice.scope].filter { !$0.isEmpty }.joined(separator: " · ")
  }

  func matches(_ filter: SourceAssistantFilter) -> Bool {
    guard filter.status == nil || filter.status == status else { return false }
    let query = filter.query.trimmingCharacters(in: .whitespacesAndNewlines)
    return query.isEmpty
      || [name, detail, status.rawValue].contains { $0.localizedCaseInsensitiveContains(query) }
  }
}

struct SourceDestinationRows: View {
  @ObservedObject var vm: RelayViewModel
  let rows: [SourceDestinationRow]
  @State private var selected: RouteEditorSelection?

  static func entries(
    source: MCPSource, vm: RelayViewModel, voicemail: VoicemailGmailController = .shared
  ) -> [SourceDestinationRow] {
    let config = vm.multiConfig
    let endpoint: CopyEndpoint
    if source == .immich, let library = config.assistantImmichDestination {
      endpoint = .storage(library.id)
    } else if let copy = CopyEndpoint(source: source.rawValue) {
      endpoint = copy
    } else {
      return []
    }
    let catalog = CopyRouteCatalog(
      vm: vm, voicemail: voicemail, endpoint: endpoint, draft: config)
    return catalog.choices(in: config).compactMap { choice in
      guard choice.id.from == endpoint else { return nil }
      var name = catalog.name(choice.id.to)
      var voice: VoicemailFlowStatus?
      if case .google(let id) = choice.id.to {
        let account = vm.googleDestinations.first { $0.id.uuidString == id }
        if let account, !account.name.isEmpty, account.name != name {
          name = account.name + " · " + name
        } else if id == "primary", vm.config.userEmail.isEmpty {
          name = "Primary Google account"
        }
        if endpoint == .voicemail {
          voice = voicemail.flowStatus(
            .init(account: account, config: account?.config ?? vm.config), vm: vm)
        }
      }
      return SourceDestinationRow(
        choice, from: endpoint, name: name, paused: endpoint == .photos && vm.photosBackupPaused,
        voicemailStatus: voice)
    }
  }

  var body: some View {
    LazyVStack(alignment: .leading, spacing: 10) {
      ForEach(rows) { row in
        HStack {
          NavigationLink(value: row.target) {
            VStack(alignment: .leading, spacing: 3) {
              Text(verbatim: row.name).lineLimit(2).truncationMode(.middle).help(row.name)
              Text(verbatim: row.detail).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityHint("Edit this destination")
          Button("Permissions…") {
            selected = RouteEditorSelection(endpoint: row.id.from, route: row.id)
          }
          .controlSize(.small)
          .accessibilityLabel("Copy permissions for " + row.name)
        }
      }
    }
    .sheet(item: $selected) { selection in
      CopyRouteEditor(
        vm: vm, endpoint: selection.endpoint, focusedRoute: selection.route,
        focusedOnly: true, open: nil)
    }
  }
}
