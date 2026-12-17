import Foundation

/// The presence of the individual list, even an empty one, disables shared access.
struct MCPIndividualReadGrant: Codable, Equatable, Sendable {
  let identity: MCPAssistantIdentity
  let sources: [MCPSource]
  let generation: UUID
  // Missing only when decoding an older policy, before migrating the shared flag.
  var previews: [MCPSource]?

  init(identity: MCPAssistantIdentity, sources: Set<MCPSource>, previews: Set<MCPSource>) {
    self.identity = identity
    self.sources = MCPCatalogRevision.legacy.sources.filter(sources.contains)
    self.previews = self.sources.filter(previews.contains)
    generation = UUID()
  }
}

extension MCPPolicySnapshot {
  public var usesIndividualLocalAccess: Bool { individualLocalReads != nil }

  /// Only the six sources previously shared by local clients. The other sources
  /// always require a separate grant for the selected resources.
  public func localReadSources(for identity: MCPAssistantIdentity?) -> Set<MCPSource> {
    guard identity?.isRemote != true else { return [] }
    guard let individualLocalReads else { return local.filter { !$0.isExpanded } }
    guard let identity, localAssistants.values.contains(identity),
      let grant = individualLocalReads[identity]
    else { return [] }
    return local.intersection(grant.sources)
  }

  public func localPreviewSources(for identity: MCPAssistantIdentity?) -> Set<MCPSource> {
    let reads = localReadSources(for: identity)
    guard let individualLocalReads else { return reads.intersection(sharedLocalPreviews) }
    guard let identity, let previews = individualLocalReads[identity]?.previews else { return [] }
    return reads.intersection(previews)
  }

  /// Preserve access for existing identified assistants once. New or anonymous
  /// connections cannot inherit these choices, even if the Mac limit increases.
  public mutating func enableIndividualLocalAccess() throws {
    guard !usesIndividualLocalAccess else { return }
    try validateLocalIdentities()
    let shared = local.filter { !$0.isExpanded }
    let known = Set(localAssistants.values)
    let previews = localPreviewSources(for: nil)
    sharedLocalPreviews = []
    individualLocalReads = [:]
    if !shared.isEmpty {
      for identity in known {
        individualLocalReads?[identity] = .init(
          identity: identity, sources: shared, previews: previews)
      }
    }
    grants = grants.filter { $0.key.isRemote || known.contains($0.key) }
  }

  public mutating func setLocalReadSources(
    _ sources: Set<MCPSource>, for identity: MCPAssistantIdentity, previews: Set<MCPSource>? = nil
  ) throws {
    guard usesIndividualLocalAccess, !identity.isRemote, localAssistants.values.contains(identity),
      sources.isSubset(of: local), sources.allSatisfy({ !$0.isExpanded })
    else { throw MCPErrorPayload.sourceDenied() }
    let previous = localPreviewSources(for: identity)
    let selected = previews ?? previous.intersection(sources)
    guard selected.isSubset(of: sources.intersection(Self.imageSources)) else {
      throw MCPErrorPayload.sourceDenied()
    }
    if sources.isEmpty {
      individualLocalReads?[identity] = nil
    } else if Set(individualLocalReads?[identity]?.sources ?? []) != sources || previous != selected
    {
      individualLocalReads?[identity] = .init(
        identity: identity, sources: sources, previews: selected)
    }
  }

  func readGeneration(for caller: MCPCallerKind) -> UUID? {
    guard !caller.isRemote, let identity = caller.identity else { return nil }
    return individualLocalReads?[identity]?.generation
  }

  private func validateLocalIdentities() throws {
    guard Set(localAssistants.values).count == localAssistants.count,
      localAssistants.allSatisfy({ name, identity in
        !name.isEmpty && !identity.isRemote
          && MCPTokenCodec.base64URLDecode(identity.digest)?.count == 32
      })
    else { throw MCPErrorPayload.sourceDenied() }
  }

  func validateIndividualReads() throws {
    guard sharedLocalPreviews.isSubset(of: local.intersection(Self.imageSources)),
      !usesIndividualLocalAccess || sharedLocalPreviews.isEmpty
    else { throw MCPErrorPayload.sourceDenied() }
    guard let individualLocalReads else { return }
    try validateLocalIdentities()
    let known = Set(localAssistants.values)
    guard grants.keys.allSatisfy({ $0.isRemote || known.contains($0) }) else {
      throw MCPErrorPayload.sourceDenied()
    }
    for (identity, grant) in individualLocalReads {
      let sources = Set(grant.sources)
      guard known.contains(identity), identity == grant.identity, !sources.isEmpty,
        sources.count == grant.sources.count, sources.isSubset(of: local),
        sources.allSatisfy({ !$0.isExpanded }), let previews = grant.previews,
        Set(previews).count == previews.count,
        Set(previews).isSubset(of: sources.intersection(Self.imageSources))
      else { throw MCPErrorPayload.sourceDenied() }
    }
  }

  mutating func narrowIndividualReads() {
    sharedLocalPreviews.formIntersection(local)
    guard let existing = individualLocalReads else { return }
    let known = Set(localAssistants.values)
    for (identity, grant) in existing {
      let retained = local.intersection(grant.sources)
      if retained.isEmpty || !known.contains(identity) {
        individualLocalReads?[identity] = nil
      } else if retained.count != grant.sources.count {
        individualLocalReads?[identity] = .init(
          identity: identity, sources: retained,
          previews: retained.intersection(grant.previews ?? []))
      }
    }
  }
}
