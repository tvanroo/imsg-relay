import Foundation
import RelayMCP
import RelayReadModel

/// Freeze exact targets, limits and saved scopes while the user reviews this one source.
struct SourceAssistantBulk: Identifiable {
  let id = UUID()
  let source: MCPSource
  let original: MCPPolicySnapshot
  let endpoint: CloudBridgeEndpointResolution
  let entries: [Entry]

  struct Entry: Identifiable {
    let row: SourceAssistantRow
    var target: AssistantTarget?
    var setup: LocalAccessDraft?
    var level: SourceAccess = .off
    var existing: AssistantDraft?
    var reason = "Review this connection individually."

    var id: String { row.id }
    var isCloud: Bool {
      if case .cloud = row.connection { return true }
      return false
    }
  }

  var changes: [Entry] { entries.filter { $0.target != nil } }
  var needsItems: [Entry] {
    source.isExpanded ? changes.filter { $0.existing?.selections[source] == nil } : []
  }

  var itemsDraft: AssistantDraft {
    var draft = AssistantDraft()
    if let maximum = needsItems.map(\.level).max() { draft.set(maximum, for: source) }
    return draft
  }

  @MainActor init(source: MCPSource, rows: [SourceAssistantRow], model: RelayMCPViewModel) {
    self.source = source
    original = model.policy
    endpoint = model.activeEndpointResolution
    let counts = Dictionary(grouping: rows, by: \.id)
    var seen = Set<String>()
    entries = rows.filter { seen.insert($0.id).inserted }.map { row in
      guard counts[row.id]?.count == 1, LiveScopedReaders.isSupportedInBuild(source) else {
        return Entry(row: row)
      }
      return Self.entry(source, row: row, model: model)
    }
  }

  @MainActor private static func entry(
    _ source: MCPSource, row: SourceAssistantRow, model: RelayMCPViewModel
  ) -> Entry {
    var result = Entry(row: row)
    let level = model.accessLimit(source, remote: result.isCloud)
    guard level != .off else {
      result.reason = "Off for this route."
      return result
    }
    let policy = model.policy
    let target: AssistantTarget
    let draft: AssistantDraft
    switch row.connection {
    case .local(let harness):
      if !source.isExpanded && !policy.usesIndividualLocalAccess {
        result.reason = "Uses the shared Mac setting."
        return result
      }
      let identity: MCPAssistantIdentity
      if let saved = model.localIdentity(for: harness) {
        identity = saved
      } else {
        // Bind an older launcher only when the user reviews the explicit setup notice.
        guard policy.localAssistants[harness.rawValue] == nil,
          let item = model.harnessDetections.first(where: { $0.harness == harness }),
          item.status == .configured, item.assistantIdentity == nil,
          let preimage = try? model.harnessService.currentPreimageSHA256(for: harness)
        else { return result }
        let setup = LocalAccessDraft(harness: harness, previous: item, preimage: preimage)
        result.setup = setup
        identity = setup.identity
      }
      target = .local(harness, identity)
      draft = AssistantDraft(local: identity, policy: policy)
    case .cloud(let grant):
      guard !model.trialShutdownRequired, model.grants.contains(grant),
        grant.canReview(source, on: model.cloudState.deviceId, at: Date()),
        !grant.pendingApproval
      else { return result }
      target = .remote(grant)
      draft = AssistantDraft(grant: grant, policy: policy)
      // A grant update replaces all remote scopes. Never drop a different source or
      // revive a stale selection because another assistant chose this resource.
      guard grant.sources.subtracting([source]) == draft.enabled.subtracting([source]),
        grant.contentSources.subtracting([source]) == draft.contentSources.subtracting([source]),
        !grant.contentSources.contains(source) || level == .full,
        policy.selections(for: grant.identity) == draft.selections
      else { return result }
      if !source.isExpanded && !grant.requestedSources.contains(source) { return result }
      if [.photos, .immich].contains(source), !draft.enabled.contains(source),
        grant.allowsPhotoPreview
      {
        result.reason = "Review preview access separately."
        return result
      }
    }
    guard draft.isValid else { return result }
    if source.isExpanded ? draft.level(source) >= level : draft.legacy.contains(source) {
      result.reason = "Already at the selected level."
      return result
    }
    result.target = target
    result.level = level
    result.existing = draft
    return result
  }

  func draft(for entry: Entry, items: AssistantDraft) -> AssistantDraft? {
    guard var draft = entry.existing else { return nil }
    if source.isExpanded {
      if draft.selections[source] == nil {
        guard let selected = items.selections[source] else { return nil }
        draft.selections[source] = selected
        if source == .folders { draft.addedFolders = items.addedFolders }
      }
      draft.set(entry.level, for: source)
    } else {
      draft.legacy.insert(source)
    }
    guard draft.isValid else { return nil }
    if let grant = entry.target?.grant {
      guard draft.permitted(for: grant, policy: original),
        draft.onlyAddsReadAccess(to: source, grant: grant, policy: original)
      else { return nil }
    }
    return draft
  }

  func canApply(_ items: AssistantDraft) -> Bool {
    !changes.isEmpty && changes.allSatisfy { draft(for: $0, items: items) != nil }
  }
}

extension RelayMCPViewModel {
  /// Recheck the exact connection on every save. Stop at the first stale or failed save.
  /// Never retry a new grant, launcher or assistant that was absent from the review.
  func applySourceBulk(_ plan: SourceAssistantBulk, items: AssistantDraft) async -> Int {
    guard plan.canApply(items), policy == plan.original else { return 0 }
    var completed = 0
    for change in plan.changes {
      guard !isTornDown, !Task.isCancelled, !isCloudBusy, !mailBusy, harnessBusyID == nil,
        localAccessDraft == nil, let target = change.target,
        accessLimit(plan.source, remote: change.isCloud) == change.level,
        let draft = plan.draft(for: change, items: items)
      else { break }
      let current: AssistantDraft
      switch target {
      case .local(_, let id): current = AssistantDraft(local: id, policy: policy)
      case .remote(let grant): current = AssistantDraft(grant: grant, policy: policy)
      }
      guard current == change.existing, policy.policyVersion == plan.original.policyVersion,
        plan.original.folderBookmarks.allSatisfy({ policy.folderBookmarks[$0.key] == $0.value })
      else { break }
      switch target {
      case .local(let harness, let identity):
        localAccessDraft = change.setup
        let saved = await saveLocalAccess(
          draft, harness: harness, identity: identity, original: policy)
        if localAccessDraft?.identity == identity { localAccessDraft = nil }
        guard saved else { return completed }
      case .remote(let grant):
        guard !trialShutdownRequired, activeEndpointResolution == plan.endpoint,
          case .saved = await saveRemote(
            draft, grant: grant, original: policy, extending: plan.source)
        else { return completed }
      }
      completed += 1
    }
    return completed
  }
}

extension AssistantDraft {
  /// An additive save may leave the previous revision in place until the server
  /// confirms its replacement. Never use that path to remove or substitute items.
  func onlyAddsReadAccess(
    to source: MCPSource, grant: CloudAuthorizedGrant, policy: MCPPolicySnapshot
  ) -> Bool {
    let previous = AssistantDraft(grant: grant, policy: policy)
    guard !grant.pendingApproval, enabled == previous.enabled.union([source]),
      ![MCPSource.photos, .immich].contains(source) || !grant.allowsPhotoPreview,
      contentSources.subtracting([source]) == previous.contentSources.subtracting([source]),
      grant.sources.isSubset(of: enabled), grant.contentSources.isSubset(of: contentSources),
      previous.selections == policy.selections(for: grant.identity),
      enabled.isSubset(of: policy.remote), contentSources.isSubset(of: policy.remoteContentSources)
    else { return false }
    return previous.selections.allSatisfy { key, original in
      guard var selection = selections[key] else { return false }
      if key == source && !original.canReadContent { selection.canReadContent = false }
      return selection == original
    }
  }
}
