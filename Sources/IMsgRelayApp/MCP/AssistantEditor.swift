import RelayMCP
import RelayReadModel
import SwiftUI

enum AssistantTarget: Identifiable {
  case local(HarnessID, MCPAssistantIdentity)
  case remote(CloudAuthorizedGrant)

  var id: String {
    switch self {
    case .local(let harness, _): "local/" + harness.rawValue
    case .remote(let grant): "cloud/" + grant.grantId
    }
  }
  var title: String {
    switch self {
    case .local(let harness, _): harness.displayName
    case .remote(let grant): grant.connectionLabel
    }
  }
  var grant: CloudAuthorizedGrant? {
    if case .remote(let grant) = self { return grant }
    return nil
  }
}

struct AssistantEditor: View {
  @Environment(\.dismiss) private var dismiss
  @ObservedObject private var mcpVM: RelayMCPViewModel
  private let target: AssistantTarget
  @State private var original: MCPPolicySnapshot
  @State private var saved: AssistantDraft
  @State private var draft: AssistantDraft
  @State private var saving = false
  @State private var error: String?

  init(mcpVM: RelayMCPViewModel, target: AssistantTarget) {
    self.mcpVM = mcpVM
    self.target = target
    let policy = mcpVM.policy
    _original = State(initialValue: policy)
    let initial: AssistantDraft
    switch target {
    case .remote(let grant):
      initial = AssistantDraft(grant: grant, policy: policy)
    case .local(_, let identity):
      initial = AssistantDraft(local: identity, policy: policy)
    }
    _saved = State(initialValue: initial)
    _draft = State(initialValue: initial)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(target.title).font(.title2.weight(.semibold)).lineLimit(2).help(target.title)
      Text(
        target.grant == nil
          ? "Choose what this local assistant can read. Shared sources apply to every local client."
          : "Review this connection only. Cloud Bridge processes results in memory. Your assistant receives them and may retain them."
      )
      .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      Divider()
      ScrollView {
        VStack(alignment: .leading, spacing: 12) {
          if let grant = target.grant {
            catalogPicker
            if mcpVM.needsReview(grant) {
              Label("Waiting for review on this Mac", systemImage: "hand.raised").foregroundStyle(
                .orange)
            }
            Text("Only requested sources are shown. To request more, reconnect the assistant.")
          }
          Text(
            "New items in selected locations are included. New locations start off. Resource names stay on this Mac. Gmail and storage copies use separate permissions."
          )
          .font(.callout).foregroundStyle(.secondary)
          ForEach(SourceGroup.allCases, id: \.self) { group in
            let sources = group.sources.filter {
              target.grant?.requestedSources.contains($0) ?? true
            }
            if !sources.isEmpty {
              Text(group.rawValue).font(.headline).accessibilityAddTraits(.isHeader)
              ForEach(sources, id: \.self) { source in
                sourceRow(source)
              }
              Divider()
            }
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .disabled(saving || !stillApproved)
      if !saving && !stillApproved && error == nil {
        Text("Permissions changed. Close this sheet, refresh and review the latest choices.")
          .foregroundStyle(.orange)
      }
      if let error {
        Text(error).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
      }
      if !draft.isValid {
        Text("Choose the missing items and categories, or set the source to Off.")
          .foregroundStyle(.orange)
      }
      HStack {
        Text(
          "\(draft.enabled.count) sources · \(draft.contentSources.count) with full content in the expanded catalog"
        )
        .font(.caption).foregroundStyle(.secondary)
        Spacer()
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
        Button(saving ? "Saving…" : "Save access") { save() }
          .keyboardShortcut(.defaultAction)
          .disabled(saving || mcpVM.isCloudBusy || !draft.isValid || !stillApproved)
      }
    }
    .padding(20)
    .frame(width: 570, height: 550)
    .interactiveDismissDisabled(saving)
  }

  private var stillApproved: Bool {
    guard mcpVM.policy == original else { return false }
    switch target {
    case .local(let harness, let identity): return mcpVM.localIdentity(for: harness) == identity
    case .remote(let grant):
      guard let deviceID = mcpVM.cloudState.deviceId else { return false }
      return grant.isActive(on: deviceID, at: Date()) && mcpVM.grants.contains(grant)
    }
  }

  private var catalogPicker: some View {
    Picker(
      "Catalog",
      selection: Binding(
        get: { draft.catalog },
        set: { catalog in
          draft.catalog = catalog
          if catalog == .legacy { draft.selections.removeAll() }
        }
      )
    ) {
      Text("Legacy · \(MCPCatalogRevision.legacy.sources.count) sources").tag(
        MCPCatalogRevision.legacy)
      Text("Expanded · \(MCPSource.allCases.count) sources").tag(MCPCatalogRevision.expanded)
    }
    .pickerStyle(.segmented)
    .accessibilityHint("Saving Legacy removes this assistant’s expanded access.")
  }

  @ViewBuilder private func sourceRow(_ source: MCPSource) -> some View {
    let remote = target.grant != nil
    let ceiling = mcpVM.accessLimit(source, remote: remote)
    let searchOnly = target.grant.map { !$0.requestedContentSources.contains(source) } ?? false
    if source.isExpanded {
      if draft.catalog == .legacy {
        LabeledContent(source.displayName, value: "Requires expanded catalog")
      } else if ceiling == .off {
        LabeledContent(
          source.displayName,
          value: remote ? "Review Mac and Cloud Bridge limits" : "Off on this Mac")
      } else {
        AssistantSourcePicker(
          source: source, maximum: searchOnly ? .search : ceiling,
          draft: $draft, bookmarks: original.folderBookmarks,
          saved: stillApproved ? saved.selections[source] : nil,
          contactsAllowed: saved.legacy.contains(.contacts)
            && mcpVM.accessLimit(.contacts, remote: remote) != .off)
      }
    } else if remote {
      Toggle(
        source.displayName,
        isOn: Binding(
          get: { draft.legacy.contains(source) },
          set: { enabled in
            if enabled { draft.legacy.insert(source) } else { draft.legacy.remove(source) }
          }
        )
      ).disabled(ceiling == .off && !draft.legacy.contains(source))
      if ceiling == .off {
        Text("Blocked by Mac or Cloud Bridge settings. Turn off here before saving.")
          .font(.caption).foregroundStyle(.secondary)
      }
    } else {
      LabeledContent(
        source.displayName, value: ceiling == .off ? "Off" : "Shared with local clients")
    }
  }

  private func save() {
    saving = true
    Task {
      defer { saving = false }
      switch target {
      case .local(let harness, let identity):
        if mcpVM.saveLocal(draft, harness: harness, identity: identity, original: original) {
          dismiss()
        } else {
          error = mcpVM.mcpErrorMessage
        }
      case .remote(let grant):
        if await mcpVM.saveRemote(draft, grant: grant, original: original) {
          dismiss()
        } else {
          error = mcpVM.cloudErrorMessage
        }
      }
    }
  }
}

private struct AssistantSourcePicker: View {
  let source: MCPSource
  let maximum: SourceAccess
  @Binding var draft: AssistantDraft
  let bookmarks: [String: Data]
  let saved: MCPResourceSelection?
  let contactsAllowed: Bool
  @State private var expanded = false
  @State private var choices: [MCPReaderResource] = []
  @State private var error: String?
  @State private var loading = false
  @State private var query = ""
  @State private var attempt = 0

  private var selection: MCPResourceSelection? { draft.selections[source] }
  private var summary: String {
    guard let selection else { return source.descriptionText }
    let count = selection.resourceIDs.count
    if count == 0 { return "Choose what to share" }
    let fields = selection.fields.sorted().map(fieldLabel).joined(separator: ", ")
    return "\(count) selected" + (fields.isEmpty ? "" : " · " + fields)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Label(source.displayName, systemImage: source.systemImage)
        Spacer()
        Picker(
          source.displayName,
          selection: Binding(
            get: { draft.level(source) },
            set: { level in
              draft.set(level, for: source)
              expanded = level != .off
            }
          )
        ) {
          ForEach(SourceAccess.allCases.filter { $0 <= maximum }, id: \.self) { level in
            Text(level.title).tag(level)
          }
        }
        .labelsHidden().accessibilityLabel(source.displayName).frame(width: 134)
      }
      Text(summary).font(.caption).foregroundStyle(.secondary)
      if selection != nil {
        DisclosureGroup("Customize \(source.displayName)", isExpanded: $expanded) {
          if expanded {
            options.task(id: attempt) { await load() }
          }
        }
      }
    }
  }

  private var options: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(source.descriptionText).foregroundStyle(.secondary)
      let fields = LiveScopedReaders.fields(for: source)
      if !fields.isEmpty && source != .safari {
        Text(source == .callHistory ? "Choose at least one direction" : "Choose categories").font(
          .headline)
        ForEach(fields, id: \.self) { field in
          Toggle(fieldLabel(field), isOn: membership(\.fields, field))
            .disabled(
              field == "queue"
                || (["voicemail", "transcripts"].contains(field) && draft.level(source) != .full))
        }
      }
      HStack {
        Text("Choose items").font(.headline)
        Spacer()
        Button("Refresh") { attempt += 1 }.disabled(loading)
        SourceSetupHelpButton(sourceID: source.rawValue)
      }
      if loading {
        ProgressView("Checking available choices…")
      } else if let error {
        Text(error).foregroundStyle(.orange)
      } else if choices.isEmpty {
        Text(
          source == .folders
            ? "Choose folders on this Mac first, then review this connection again."
            : "No eligible items found. Check setup or refresh after syncing."
        ).foregroundStyle(.secondary)
      } else {
        if choices.count > 8 || !query.isEmpty {
          TextField("Filter choices", text: $query).textFieldStyle(.roundedBorder)
        }
        LazyVStack(alignment: .leading, spacing: 6) {
          ForEach(
            choices.filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) }
          ) { item in
            Toggle(isOn: membership(\.resourceIDs, item.id)) { Text(verbatim: item.title) }
          }
        }
      }
      if let selection, !selection.resourceIDs.isSubset(of: choices.map(\.id)), !loading {
        Text("Some selections aren’t available. They stay selected until you remove them.")
          .foregroundStyle(.orange)
        Button("Remove unavailable selections") {
          draft.selections[source]?.resourceIDs.formIntersection(choices.map(\.id))
        }
      }
      if let saved {
        SourceReadinessSelectionCheck(
          source: source, selection: saved, contactsAllowed: contactsAllowed)
      }
    }
    .font(.callout).padding(.vertical, 8)
  }

  private func fieldLabel(_ field: String) -> String {
    switch field {
    case "tabs": "iCloud tabs"
    case "queue": "Playing Next (unavailable)"
    case "voicemail": "Voicemail text (full content only)"
    case "transcripts": "Cached transcripts (full content only)"
    default: field.replacingOccurrences(of: "_", with: " ").capitalized
    }
  }

  private func membership(
    _ property: WritableKeyPath<MCPResourceSelection, Set<String>>, _ id: String
  ) -> Binding<Bool> {
    Binding(
      get: { selection?[keyPath: property].contains(id) ?? false },
      set: { on in
        guard var value = selection else { return }
        if on { value[keyPath: property].insert(id) } else { value[keyPath: property].remove(id) }
        if source == .folders { value.bookmarks = [:] }
        if source == .safari {
          let categories = choices.filter { value.resourceIDs.contains($0.id) }.compactMap(
            \.requiredField)
          value.fields = Set(categories)
        }
        draft.selections[source] = value
      })
  }

  private func load() async {
    loading = true
    query = ""
    error = nil
    choices = []
    defer { if !Task.isCancelled { loading = false } }
    do {
      let items: [MCPReaderResource]
      if source == .folders {
        items = await FolderChoice.choices(bookmarks).filter(\.available).map {
          MCPReaderResource(id: $0.id, title: $0.title)
        }
      } else {
        guard let reader = LiveScopedReaders.make()[source] else { throw ReaderError.unsupported }
        items = try await reader.resources()
      }
      guard !Task.isCancelled else { return }
      choices = items
    } catch {
      guard !Task.isCancelled else { return }
      switch error as? ReaderError {
      case .unsupported, .invalid:
        self.error = "This layout isn’t supported. Check setup for details."
      case .busy: self.error = "The source is busy. Retry after it finishes updating."
      case .denied: self.error = "This Mac needs permission. Check setup, then refresh."
      default: self.error = "Choices are unavailable. Check setup and refresh."
      }
    }
  }
}
