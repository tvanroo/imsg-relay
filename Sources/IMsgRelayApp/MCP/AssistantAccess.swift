import Foundation
import RelayMCP
import RelayReadModel

extension CloudAuthorizedGrant {
  var identity: MCPAssistantIdentity { .remote(deviceID: deviceId, grantID: grantId) }

  var connectionLabel: String { "\(clientName) · \(grantId.suffix(8))" }

  var caller: MCPCallerKind {
    .remote(
      grantID: grantId, approvedSources: sources, previewAllowed: allowsPhotoPreview,
      deviceID: deviceId, contentSources: contentSources,
      catalogRevision: MCPCatalogRevision(rawValue: catalogRevision) ?? .legacy,
      grantRevision: grantRevision)
  }
}

struct AssistantDraft: Equatable {
  var legacy: Set<MCPSource> = []
  var selections: [MCPSource: MCPResourceSelection] = [:]
  var catalog: MCPCatalogRevision = .expanded

  init() {}

  init(grant: CloudAuthorizedGrant, policy: MCPPolicySnapshot) {
    legacy = grant.sources.filter { !$0.isExpanded }
    catalog = MCPCatalogRevision(rawValue: grant.catalogRevision) ?? .legacy
    for source in grant.sources where source.isExpanded {
      selections[source] = policy.effectiveSelection(for: grant.caller, source: source)
    }
  }

  init(local identity: MCPAssistantIdentity, policy: MCPPolicySnapshot) {
    legacy = policy.local.filter { !$0.isExpanded }
    selections = policy.selections(for: identity)
  }

  var enabled: Set<MCPSource> { legacy.union(selections.keys) }
  var contentSources: Set<MCPSource> { Set(selections.filter(\.value.canReadContent).keys) }

  func level(_ source: MCPSource) -> SourceAccess {
    guard let selection = selections[source] else { return .off }
    return selection.canReadContent ? .full : .search
  }

  mutating func set(_ level: SourceAccess, for source: MCPSource) {
    guard source.isExpanded else { return }
    guard level != .off else {
      selections[source] = nil
      return
    }
    var selection = selections[source] ?? MCPResourceSelection(resourceIDs: [])
    selection.canReadContent = level == .full
    if level == .search { selection.fields.subtract(["voicemail", "transcripts"]) }
    selections[source] = selection
  }

  var isValid: Bool {
    guard catalog == .expanded || selections.isEmpty else { return false }
    return selections.allSatisfy { source, selection in
      let fields = Set(LiveScopedReaders.fields(for: source))
      guard source.isExpanded, !selection.resourceIDs.isEmpty,
        fields.isEmpty || !selection.fields.isEmpty, selection.fields.isSubset(of: fields),
        selection.canReadContent || selection.fields.isDisjoint(with: ["voicemail", "transcripts"])
      else { return false }
      if source == .callHistory {
        return !selection.fields.isDisjoint(with: ["incoming", "outgoing"])
      }
      if source == .podcasts { return !selection.fields.isDisjoint(with: ["saved", "playback"]) }
      return true
    }
  }
}

extension RelayMCPViewModel {
  func needsReview(_ grant: CloudAuthorizedGrant) -> Bool {
    guard grant.sources.contains(where: \.isExpanded) else { return grant.pendingApproval }
    return grant.pendingApproval || policy.grantRevision(for: grant.identity) != grant.grantRevision
      || !grant.sources.filter(\.isExpanded).isSubset(
        of: policy.selections(for: grant.identity).keys)
  }

  func effectiveCloudSources(for grant: CloudAuthorizedGrant) -> Set<MCPSource> {
    guard let deviceID = cloudState.deviceId, grant.isActive(on: deviceID, at: Date()) else {
      return []
    }
    return grant.sources.filter { policy.isAllowed(source: $0, for: grant.caller) }
  }

  func localIdentity(for harness: HarnessID) -> MCPAssistantIdentity? {
    guard let identity = policy.localAssistants[harness.rawValue],
      harnessDetections.contains(where: {
        $0.harness == harness && $0.status == .configured && $0.assistantIdentity == identity
      })
    else { return nil }
    return identity
  }

  func effectiveLocalSources(for harness: HarnessID) -> Set<MCPSource> {
    let shared = policy.local.filter { !$0.isExpanded }
    guard let identity = localIdentity(for: harness) else { return shared }
    return shared.union(policy.selections(for: identity).keys)
  }

  func saveLocal(
    _ draft: AssistantDraft, harness: HarnessID, identity: MCPAssistantIdentity,
    original: MCPPolicySnapshot
  ) -> Bool {
    guard draft.isValid, localIdentity(for: harness) == identity, policyStore.snapshot() == original
    else {
      mcpErrorMessage =
        "The client or permissions changed. Reopen this assistant and review your choices."
      return false
    }
    do {
      policy = try policyStore.setSelections(draft.selections, for: identity)
      mcpErrorMessage = nil
      return true
    } catch {
      mcpErrorMessage =
        "Couldn’t save permissions. Previous access still applies. Check the selections and retry."
      return false
    }
  }

  func saveRemote(
    _ draft: AssistantDraft, grant: CloudAuthorizedGrant,
    original: MCPPolicySnapshot
  ) async -> Bool {
    guard let deviceID = cloudState.deviceId,
      grant.isActive(on: deviceID, at: Date()), grants.contains(grant),
      !isCloudBusy, policyStore.snapshot() == original,
      draft.isValid, draft.enabled.isSubset(of: grant.requestedSources),
      draft.contentSources.isSubset(of: grant.requestedContentSources),
      draft.enabled.isSubset(of: original.remote),
      draft.contentSources.isSubset(of: original.remoteContentSources)
    else {
      cloudErrorMessage =
        "The request or permissions changed. Refresh Cloud Bridge and review this connection."
      return false
    }
    isCloudBusy = true
    defer { isCloudBusy = false }
    do {
      // Stop expanded reads before the network hop. An ambiguous reply must never
      // restore an older, more permissive grant, including a resource-only change.
      policy = try policyStore.setSelections([:], for: grant.identity)
    } catch {
      cloudErrorMessage =
        "Couldn’t save on this Mac. Previous access still applies. Retry before leaving."
      return false
    }
    let cleared = policy
    do {
      let result = try await cloudClient.updateGrant(
        deviceId: deviceID, grantId: grant.grantId, grantRevision: grant.grantRevision,
        catalogRevision: draft.catalog.rawValue, sources: draft.enabled,
        contentSources: draft.contentSources)
      guard cloudState.deviceId == deviceID, result.isActive(on: deviceID, at: Date()),
        result.grantId == grant.grantId, result.grantRevision > grant.grantRevision,
        result.sources == draft.enabled, result.contentSources == draft.contentSources,
        result.catalogRevision == draft.catalog.rawValue, !result.pendingApproval,
        policyStore.snapshot() == cleared, let index = grants.firstIndex(of: grant)
      else { throw MCPErrorPayload.consentChanged() }
      grants[index] = result
      policy = try policyStore.setSelections(
        draft.selections, for: grant.identity, grantRevision: result.grantRevision)
      cloudStatusMessage = "Saved access for \(result.connectionLabel)."
      cloudErrorMessage = nil
      return true
    } catch {
      cloudErrorMessage =
        "Couldn’t confirm the change. Expanded access for this assistant is off on this Mac. Refresh Cloud Bridge, then review and save again."
      return false
    }
  }
}
