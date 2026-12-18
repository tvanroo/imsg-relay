import RelayMCP
import RelayReadModel

extension AssistantDraft {
  func missingLocations(grant: CloudAuthorizedGrant, policy: MCPPolicySnapshot) -> Set<MCPSource> {
    policy.supportedRemoteSources.intersection(grant.requestedSources)
      .filter { $0.isExpanded && selections[$0] == nil }
  }

  func fullAccess(
    grant: CloudAuthorizedGrant, policy: MCPPolicySnapshot,
    catalog: [MCPSource: [MCPReaderResource]]
  ) -> AssistantDraft {
    var reviewed = self
    for source in missingLocations(grant: grant, policy: policy) {
      guard let items = catalog[source], !items.isEmpty else { continue }
      let full =
        policy.localContentSources.contains(source)
        && policy.remoteContentSources.contains(source)
        && grant.requestedContentSources.contains(source)
      var fields = Set(LiveScopedReaders.fields(for: source))
      if source == .safari { fields.formIntersection(items.compactMap(\.requiredField)) }
      if !full { fields.subtract(["voicemail", "transcripts"]) }
      reviewed.selections[source] = MCPResourceSelection(
        resourceIDs: Set(items.map(\.id)), fields: fields, canReadContent: full)
    }
    return AssistantPermissionPreset.fullAccess.sources(
      saved: reviewed, policy: policy, grant: grant)
  }
}
