import RelayMCP
import RelayReadModel
import SwiftUI

struct AssistantEditor: View {
  @Environment(\.dismiss) private var dismiss
  @ObservedObject private var mcpVM: RelayMCPViewModel
  @State private var target: AssistantTarget
  @State private var stale = false
  @State private var original: MCPPolicySnapshot
  @State private var saved: AssistantDraft
  @State private var draft: AssistantDraft
  @State private var saving = false
  @State private var confirmIndividual = false
  @State private var error: String?

  private let firstSource: MCPSource?

  init(mcpVM: RelayMCPViewModel, target: AssistantTarget, firstSource: MCPSource? = nil) {
    self.firstSource = firstSource
    self.mcpVM = mcpVM
    _target = State(initialValue: target)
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
      AssistantReadBoundary()
      Divider()
      ScrollView {
        VStack(alignment: .leading, spacing: 12) {
          if let grant = target.grant {
            Text(
              "Cloud Bridge handles results in memory. Your assistant may keep results it receives."
            )
            .font(.callout).foregroundStyle(.secondary)
            if mcpVM.needsReview(grant) {
              Label("Waiting for review on this Mac", systemImage: "hand.raised").foregroundStyle(
                .orange)
            }
          } else if case .local(let harness, _) = target,
            mcpVM.localIdentity(for: harness) == nil,
            !draft.selections.isEmpty || draft.individualLocalAccess
          {
            Text(
              "Restart this assistant after saving to use its new connection."
            )
            .foregroundStyle(.secondary)
          }
          if target.grant == nil && !saved.individualLocalAccess {
            LocalAccessChoice(draft: $draft, saved: saved)
          }
          if let firstSource {
            sourceRow(firstSource)
            Divider()
          }
          AssistantBulkAccess(target: target, original: original, mcpVM: mcpVM, draft: $draft)
          Text(
            "New items in selected locations are included. New locations start off."
          )
          .font(.callout).foregroundStyle(.secondary)
          ForEach(SourceGroup.allCases, id: \.self) { group in
            Text(group.rawValue).font(.headline).accessibilityAddTraits(.isHeader)
            ForEach(group.sources.filter { $0 != firstSource }, id: \.self) { source in
              sourceRow(source)
            }
            Divider()
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .disabled(saving || !stillApproved)
      if !saving && !stillApproved {
        let recovery = target.grant.flatMap { mcpVM.recoveryForMissingGrant($0) }
        HStack {
          Text(recovery ?? error ?? "Access changed. Review the latest choices before saving.")
            .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
          if target.grant != nil && recovery == nil {
            Button("Reload choices") { reloadGrant() }
          }
        }
      } else if let error {
        Text(error).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
      }
      if !draft.isValid && stillApproved {
        Text(
          draft.selectionLimitMessage
            ?? "Choose the missing items and categories, or set the source to Off."
        )
        .foregroundStyle(.orange)
      }
      HStack {
        let available = LiveScopedReaders.supportedSources
        Text(
          "\(draft.enabled.intersection(available).count) of \(available.count) available sources on"
        )
        .font(.caption).foregroundStyle(.secondary)
        Spacer()
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
        Button(saving ? "Saving…" : error == nil ? "Save access" : "Try again") {
          if target.grant == nil && draft.needsLocalConfirmation(saved: saved) {
            confirmIndividual = true
          } else {
            save()
          }
        }
        .keyboardShortcut(.defaultAction)
        .disabled(saving || mcpVM.isCloudBusy || !draft.isValid || !stillApproved)
      }
    }
    .padding(20)
    .frame(width: 570, height: 550)
    .interactiveDismissDisabled(saving)
    .alert("Separate local assistant access on this Mac?", isPresented: $confirmIndividual) {
      Button("Cancel", role: .cancel) {}
      Button("Separate and save") { if stillApproved { save() } }
    } message: {
      Text(
        """
        Other identified assistants keep their current access. Older connections without an identity \
        stop reading until you set them up individually. This change applies to all local assistants \
        and can’t be undone here.
        """
      )
    }
  }

  private var stillApproved: Bool {
    guard !stale, mcpVM.policy == original else { return false }
    switch target {
    case .local(let harness, let identity):
      return mcpVM.canEditLocalAccess(harness: harness, identity: identity)
    case .remote(let grant):
      guard let deviceID = mcpVM.cloudState.deviceId else { return false }
      return grant.isActive(on: deviceID, at: Date()) && mcpVM.grants.contains(grant)
    }
  }

  @ViewBuilder private func sourceRow(_ source: MCPSource) -> some View {
    let remote = target.grant != nil
    let ceiling = mcpVM.accessLimit(source, remote: remote)
    if let problem = SourceReadiness.unsupportedInBuild(source) {
      HStack {
        Label(source.displayName, systemImage: source.systemImage)
        Spacer()
        if draft.level(source) != .off {
          Button("Turn off") { draft.set(.off, for: source) }
            .accessibilityLabel("Turn off saved access to \(source.displayName)")
        }
      }
      Text(problem.detail).font(.caption).foregroundStyle(.secondary)
    } else if source.isExpanded {
      let maximum = draft.maximum(source, grant: target.grant)
      AssistantSourcePicker(
        source: source, maximum: maximum,
        draft: $draft, bookmarks: original.folderBookmarks,
        saved: stillApproved ? saved.selections[source] : nil,
        contactsAllowed: saved.legacy.contains(.contacts)
          && mcpVM.accessLimit(.contacts, remote: remote) != .off)
      if maximum == .off {
        Text("Off until this assistant’s current request is reviewed.")
          .font(.caption).foregroundStyle(.secondary)
      } else if draft.level(source) > ceiling {
        Text(
          remote
            ? "Saving also enables this level on this Mac and in Cloud Bridge. Other assistants need separate approval."
            : "Saving also enables this level on this Mac. Other assistants need separate approval."
        )
        .font(.caption).foregroundStyle(.secondary)
      }
    } else {
      AssistantReadRow(
        source: source, local: !remote,
        requested: target.grant?.requestedSources.contains(source) ?? true,
        available: ceiling != .off, draft: $draft,
        cloudPreviews: target.grant.map {
          CloudPreviewStatus(
            approved: $0.allowsPhotoPreview, allowedOnMac: original.photoPreviewAllowed)
        })
    }
  }

  private func reloadGrant() {
    guard let previous = target.grant else { return }
    saving = true
    Task {
      defer { saving = false }
      guard await mcpVM.refreshCloudStatus(), mcpVM.cloudErrorMessage == nil,
        let latest = mcpVM.grants.first(where: {
          $0.identity == previous.identity && $0.clientId == previous.clientId
        })
      else {
        error = "Couldn’t load the latest access. Try Reload choices again."
        return
      }
      mcpVM.policy = mcpVM.policyStore.reload()
      original = mcpVM.policy
      target = .remote(latest)
      saved = AssistantDraft(grant: latest, policy: original)
      draft = saved
      stale = false
      error = nil
    }
  }

  private func save() {
    saving = true
    error = nil
    Task {
      defer { saving = false }
      switch target {
      case .local(let harness, let identity):
        if await mcpVM.saveLocalAccess(
          draft, harness: harness, identity: identity, original: original)
        {
          dismiss()
        } else {
          error = mcpVM.mcpErrorMessage
        }
      case .remote(let grant):
        switch await mcpVM.saveRemote(draft, grant: grant, original: original) {
        case .saved: dismiss()
        case .changed: stale = true
        case .retry(let current, let message):
          original = current
          saved = AssistantDraft(grant: grant, policy: current)
          error = message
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
  @State private var catalog: [MCPReaderResource]?
  private var choices: [MCPReaderResource] { catalog ?? [] }
  @State private var filter = AssistantResourceFilter()
  @State private var error: String?
  @State private var loading = false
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
        .labelsHidden().accessibilityLabel("Read access to " + source.displayName).frame(width: 134)
        .disabled(maximum == .off)
      }
      Text(summary).font(.caption).foregroundStyle(.secondary)
      if let selection {
        if selection.exceedsLimit(for: source), let limit = MCPResourceSelection.limit(for: source)
        {
          let extra = selection.resourceIDs.count - limit
          Label(
            extra == 1 ? "Deselect 1 item to save." : "Deselect \(extra) items to save.",
            systemImage: "hand.raised"
          )
          .font(.caption).foregroundStyle(.orange)
        } else if !draft.isComplete(source) {
          Label("Choose items and any required categories below.", systemImage: "hand.raised")
            .font(.caption).foregroundStyle(.orange)
        }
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
        if source == .folders {
          Button("Choose folders…") { chooseFolders() }.disabled(loading)
        }
        Button("Refresh") { attempt += 1 }.disabled(loading)
        SourceSetupHelpButton(sourceID: source.rawValue)
      }
      if let hint = draft.selectionHint(for: source) {
        Text(hint).font(.caption).foregroundStyle(.secondary)
      }
      let books = BookAccessChoices(source: source, catalog: catalog ?? [], selection: selection)
      let choices = books.items
      let missing = selection.map { !$0.resourceIDs.isSubset(of: choices.map(\.id)) } ?? false
      if loading {
        ProgressView("Checking available choices…")
      } else if let error {
        Text(error).foregroundStyle(.orange)
      } else if choices.isEmpty {
        Text(
          source == .folders
            ? "Choose a folder above to allow read-only access."
            : "No eligible items found. Check setup or refresh after syncing."
        ).foregroundStyle(.secondary)
      } else {
        let visible = filter.visibleItems(in: choices, source: source, selection: selection)
        if filter.showsControls(count: choices.count) {
          HStack {
            TextField("Filter choices", text: $filter.query).textFieldStyle(.roundedBorder)
            Toggle("Selected only", isOn: $filter.selectedOnly)
          }
          if filter.active {
            HStack {
              Text(
                visible.isEmpty
                  ? "No matching items." : "Showing \(visible.count) of \(choices.count) items"
              )
              .foregroundStyle(.secondary)
              Button("Clear filters") { filter = AssistantResourceFilter() }
                .accessibilityLabel("Clear filters for " + source.displayName)
            }
          }
        }
        LazyVStack(alignment: .leading, spacing: 6) {
          ForEach(visible) { item in
            Toggle(isOn: membership(\.resourceIDs, item.id)) { Text(verbatim: item.title) }
              .disabled(
                selection?.canToggleResource(item.id, for: source) != true
                  || (source == .safari && missing
                    && selection?.fields.contains(item.requiredField ?? "") != true)
              )
            if source == .books, item.requiredField == "library", let selection,
              selection.resourceIDs.contains(item.id),
              !selection.fields.isDisjoint(with: ["notes", "highlights"])
            {
              BookAccessNotice(
                title: item.title, canUpdate: books.replacements[item.id] != nil,
                fields: selection.fields
              ) {
                guard var current = draft.selections[.books] else { return }
                books.replace(item.id, in: &current)
                draft.selections[.books] = current
              }
            }
          }
        }
      }
      if catalog != nil, !loading, error == nil, missing {
        Text(
          source == .safari
            ? "Some Safari choices are unavailable. Refresh or remove them before adding a new category."
            : "Some selections aren’t available. They stay selected until you remove them."
        )
        .foregroundStyle(.orange)
        Button("Remove unavailable selections") {
          draft.removeUnavailableResources(for: source, catalog: choices)
        }
      }
      if let saved, catalog != nil, error == nil, !saved.exceedsLimit(for: source) {
        SourceReadinessSelectionCheck(
          source: source, selection: saved,
          choices: BookAccessChoices(source: source, catalog: catalog ?? [], selection: saved)
            .items,
          contactsAllowed: contactsAllowed)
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
      get: {
        guard let selection, selection[keyPath: property].contains(id) else { return false }
        if source != .safari { return true }
        guard let field = choices.first(where: { $0.id == id })?.requiredField else { return false }
        return selection.fields.contains(field)
      },
      set: { on in
        guard var value = selection else { return }
        if on { value[keyPath: property].insert(id) } else { value[keyPath: property].remove(id) }
        if source == .folders { value.bookmarks = [:] }
        if source == .safari {
          draft.setSafariChoice(id, enabled: on, catalog: choices)
          return
        }
        draft.selections[source] = value
      })
  }

  private var availableBookmarks: [String: Data] {
    bookmarks.merging(draft.addedFolders, uniquingKeysWith: { saved, _ in saved })
  }

  private func chooseFolders() {
    do {
      let existing = choices.map { FolderChoice(id: $0.id, title: $0.title, available: true) }
      let additions = try FolderAccessView.chooseFolders(excluding: existing)
      guard !additions.isEmpty else { return }
      // Newly selected folders must remain visible before the user saves access.
      filter.query = ""
      draft.addedFolders.merge(additions) { saved, _ in saved }
      draft.selections[.folders]?.resourceIDs.formUnion(additions.keys)
      attempt += 1
    } catch {
      self.error = FolderAccessView.choiceError
    }
  }

  private func load() async {
    loading = true
    error = nil
    catalog = nil
    defer { if !Task.isCancelled { loading = false } }
    do {
      let items: [MCPReaderResource]
      if source == .folders {
        items = await FolderChoice.choices(availableBookmarks).filter(\.available).map {
          MCPReaderResource(id: $0.id, title: $0.title)
        }
      } else {
        guard let reader = LiveScopedReaders.make()[source] else { throw ReaderError.unsupported }
        items = try await reader.resources()
      }
      guard !Task.isCancelled else { return }
      catalog = items
    } catch {
      guard !Task.isCancelled else { return }
      switch error as? ReaderError {
      case .unsupported, .invalid:
        self.error = "This layout isn’t supported. Check setup for details."
      case .tooLarge:
        self.error =
          "The full list is too large to show. Saved choices are unchanged. Choose Off to stop sharing this source."
      case .busy: self.error = "The source is busy. Retry after it finishes updating."
      case .denied: self.error = "This Mac needs permission. Check setup, then refresh."
      default: self.error = "Choices are unavailable. Check setup and refresh."
      }
    }
  }
}
