import Foundation

struct MCPAssistantGrant: Codable, Equatable, Sendable {
  var revision: Int
  var generation = UUID()
  var selections: [MCPSource: MCPResourceSelection]
}

struct MCPScopedPolicy: Codable, Sendable {
  let schema: Int
  let local: [MCPSource]
  let remote: [MCPSource]
  let localContent: [MCPSource]
  let remoteContent: [MCPSource]
  let versions: [String: Int]
  let bookmarks: [String: Data]
  let assistants: [String: MCPAssistantIdentity]
  let grants: [MCPAssistantIdentity: MCPAssistantGrant]

  init(_ snapshot: MCPPolicySnapshot) {
    schema = 2
    let sources = MCPSource.allCases.filter(\.isExpanded)
    local = sources.filter(snapshot.local.contains)
    remote = sources.filter(snapshot.remote.contains)
    localContent = sources.filter(snapshot.localContentSources.contains)
    remoteContent = sources.filter(snapshot.remoteContentSources.contains)
    versions = snapshot.sourceVersions.filter { MCPSource(rawValue: $0.key)?.isExpanded == true }
    bookmarks = snapshot.folderBookmarks
    assistants = snapshot.localAssistants
    grants = snapshot.grants
  }

  var isEmpty: Bool {
    local.isEmpty && versions.isEmpty && bookmarks.isEmpty && assistants.isEmpty && grants.isEmpty
  }
}

extension MCPPolicySnapshot {
  mutating func apply(_ scoped: MCPScopedPolicy) throws {
    guard scoped.schema == 2,
      [scoped.local, scoped.remote, scoped.localContent, scoped.remoteContent].allSatisfy({
        Set($0).count == $0.count && $0.allSatisfy(\.isExpanded)
      }),
      scoped.versions.keys.allSatisfy({ MCPSource(rawValue: $0)?.isExpanded == true })
    else { throw MCPErrorPayload.sourceDenied() }
    local.formUnion(scoped.local)
    remote.formUnion(scoped.remote)
    localContentSources = Set(scoped.localContent)
    remoteContentSources = Set(scoped.remoteContent)
    sourceVersions.merge(scoped.versions) { _, new in new }
    grants = scoped.grants
    folderBookmarks = scoped.bookmarks
    localAssistants = scoped.assistants
    try validate()
  }

  public func grantRevision(for assistant: MCPAssistantIdentity) -> Int? {
    grants[assistant]?.revision
  }

  public func selections(for assistant: MCPAssistantIdentity) -> [MCPSource: MCPResourceSelection] {
    var result = grants[assistant]?.selections ?? [:]
    if let roots = result[.folders]?.resourceIDs {
      result[.folders]?.bookmarks = folderBookmarks.filter { roots.contains($0.key) }
    }
    return result
  }

  public func effectiveSelection(for caller: MCPCallerKind, source: MCPSource)
    -> MCPResourceSelection?
  {
    guard source.isExpanded, caller.allows(source: source),
      (caller.isRemote ? remote : local).contains(source),
      let assistant = caller.identity, let grant = grants[assistant],
      !caller.isRemote || grant.revision == caller.grantRevision,
      var result = selections(for: assistant)[source]
    else { return nil }
    result.canReadContent =
      result.canReadContent && caller.allowsContent(source: source)
      && (caller.isRemote ? remoteContentSources : localContentSources).contains(source)
    if !result.canReadContent { result.fields.subtract(["voicemail", "transcripts"]) }
    return result
  }

  func generation(for caller: MCPCallerKind) -> UUID? {
    caller.identity.flatMap { grants[$0]?.generation }
  }

  func validate() throws {
    guard (1..<Int(UInt32.max)).contains(policyVersion),
      sourceVersions.allSatisfy({
        MCPSource(rawValue: $0.key) != nil && (0..<Int(UInt32.max)).contains($0.value)
      }),
      remote.isSubset(of: local), localContentSources.allSatisfy(\.isExpanded),
      localContentSources.isSubset(of: local), remoteContentSources.isSubset(of: remote),
      remoteContentSources.isSubset(of: localContentSources),
      folderBookmarks.allSatisfy({
        UUID(uuidString: $0.key) != nil && (1...65_536).contains($0.value.count)
      }),
      localAssistants.values.allSatisfy({ !$0.isRemote })
    else { throw MCPErrorPayload.sourceDenied() }
    for (assistant, grant) in grants {
      guard MCPTokenCodec.base64URLDecode(assistant.digest)?.count == 32,
        grant.revision > 0, !grant.selections.isEmpty
      else { throw MCPErrorPayload.sourceDenied() }
      for (source, selection) in grant.selections {
        let fields = Set(LiveScopedReaders.fields(for: source))
        let content = assistant.isRemote ? remoteContentSources : localContentSources
        guard source.isExpanded, (assistant.isRemote ? remote : local).contains(source),
          !selection.canReadContent || content.contains(source),
          selection.canReadContent
            || selection.fields.isDisjoint(with: ["voicemail", "transcripts"]),
          selection.fields.isSubset(of: fields), fields.isEmpty || !selection.fields.isEmpty,
          source != .callHistory || !selection.fields.isDisjoint(with: ["incoming", "outgoing"]),
          source != .podcasts || !selection.fields.isDisjoint(with: ["playback", "saved"]),
          selection.bookmarks.isEmpty,
          !selection.resourceIDs.isEmpty,
          selection.resourceIDs.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 4096 && $0 != "*" }),
          source != .folders || selection.resourceIDs.isSubset(of: folderBookmarks.keys)
        else { throw MCPErrorPayload.sourceDenied() }
      }
    }
  }

  // Persist reductions. Lifting a device ceiling later must never expand a prior grant.
  mutating func narrowGrants(previous: Self) {
    localContentSources.formIntersection(local)
    remoteContentSources.formIntersection(remote.intersection(localContentSources))
    for identity in Set(previous.localAssistants.values).subtracting(localAssistants.values) {
      grants[identity] = nil
    }
    let removed = previous.folderBookmarks.keys.filter {
      previous.folderBookmarks[$0] != folderBookmarks[$0]
    }
    for (assistant, var grant) in grants {
      let sources = assistant.isRemote ? remote : local
      let content = assistant.isRemote ? remoteContentSources : localContentSources
      for (source, var selection) in grant.selections {
        if source == .folders { selection.resourceIDs.subtract(removed) }
        if !content.contains(source) {
          selection.canReadContent = false
          selection.fields.subtract(["voicemail", "transcripts"])
        }
        grant.selections[source] =
          sources.contains(source) && !selection.resourceIDs.isEmpty ? selection : nil
      }
      if grant != previous.grants[assistant] { grant.generation = UUID() }
      grants[assistant] = grant.selections.isEmpty ? nil : grant
    }
  }
}

extension MCPPolicyStore {
  @discardableResult
  public func setSelections(
    _ selections: [MCPSource: MCPResourceSelection],
    for assistant: MCPAssistantIdentity, grantRevision: Int = 1
  ) throws -> MCPPolicySnapshot {
    try update { policy in
      guard !selections.isEmpty else {
        policy.grants[assistant] = nil
        return
      }
      // Check new grants here, outside decode and general policy validation. Older
      // oversized selections must remain loadable so they can be narrowed or revoked.
      guard selections.allSatisfy({ !$0.value.exceedsLimit(for: $0.key) }) else {
        throw MCPErrorPayload.sourceDenied()
      }
      var normalized = selections
      if let folders = selections[.folders] {
        for (id, data) in folders.bookmarks {
          guard policy.folderBookmarks[id] == data, folders.resourceIDs.contains(id) else {
            throw MCPErrorPayload.sourceDenied()
          }
        }
        normalized[.folders]?.bookmarks = [:]
      }
      if let old = policy.grants[assistant] {
        if old.revision == grantRevision, old.selections == normalized { return }
        if assistant.isRemote && grantRevision <= old.revision {
          throw MCPErrorPayload.consentChanged()
        }
      }
      policy.grants[assistant] = MCPAssistantGrant(revision: grantRevision, selections: normalized)
      try policy.validate()
    }
  }
}
