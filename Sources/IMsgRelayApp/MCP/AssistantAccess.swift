import Foundation
import RelayMCP
import RelayReadModel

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

extension CloudAuthorizedGrant {
  var identity: MCPAssistantIdentity { .remote(deviceID: deviceId, grantID: grantId) }

  var connectionLabel: String { "\(clientName) · \(grantId.suffix(8))" }

  // A previously paired assistant can request a new source from this screen.
  // Visibility never implies permission. Pending requests retain their original scope.
  func canReview(_ source: MCPSource, on deviceID: String?, at date: Date) -> Bool {
    guard let deviceID, isActive(on: deviceID, at: date) else { return false }
    return requestedSources.contains(source) || sources.contains(source)
      || (source.isExpanded && !pendingApproval)
  }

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
  var addedFolders: [String: Data] = [:]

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
    guard LiveScopedReaders.isSupportedInBuild(source) else { return }
    catalog = .expanded
    var selection = selections[source] ?? MCPResourceSelection(resourceIDs: [])
    selection.canReadContent = level == .full
    if level == .search { selection.fields.subtract(["voicemail", "transcripts"]) }
    selections[source] = selection
  }

  func selectionHint(for source: MCPSource) -> String? {
    guard let count = selections[source]?.resourceIDs.count,
      let limit = MCPResourceSelection.limit(for: source),
      count <= limit
    else { return nil }
    return count == limit
      ? "Deselect an item before choosing another."
      : "Choose up to \(limit) items for this assistant."
  }

  var selectionLimitMessage: String? {
    guard
      let source = MCPSource.allCases.first(where: {
        selections[$0]?.exceedsLimit(for: $0) == true
      }), let limit = MCPResourceSelection.limit(for: source)
    else { return nil }
    return "Choose up to \(limit) items in \(source.displayName), or turn it off."
  }

  mutating func removeUnavailableResources(for source: MCPSource, catalog: [MCPReaderResource]?) {
    // A failed refresh says nothing about which saved choices still exist.
    guard let catalog, var selection = selections[source] else { return }
    selection.resourceIDs.formIntersection(catalog.map(\.id))
    if source == .safari {
      selection.fields.formIntersection(
        catalog.filter { selection.resourceIDs.contains($0.id) }.compactMap(\.requiredField))
    }
    selections[source] = selection
  }

  mutating func setSafariChoice(_ id: String, enabled: Bool, catalog: [MCPReaderResource]) {
    guard var selection = selections[.safari],
      let field = catalog.first(where: { $0.id == id })?.requiredField
    else { return }
    if enabled {
      if !selection.fields.contains(field) {
        // A saved ID with no matching field is inactive. Enabling one choice
        // must not reactivate another previously inactive ID of the same kind.
        // An unavailable ID is opaque. Leave it in place until it returns
        // or the user explicitly removes it before enabling a new category.
        guard selection.resourceIDs.isSubset(of: catalog.map(\.id)) else { return }
        selection.resourceIDs.subtract(catalog.filter { $0.requiredField == field }.map(\.id))
      }
      selection.resourceIDs.insert(id)
      selection.fields.insert(field)
    } else {
      selection.resourceIDs.remove(id)
      if !catalog.contains(where: {
        $0.requiredField == field && selection.resourceIDs.contains($0.id)
      }) {
        selection.fields.remove(field)
      }
    }
    selections[.safari] = selection
  }

  var isValid: Bool {
    guard catalog == .expanded || selections.isEmpty, legacy.allSatisfy({ !$0.isExpanded })
    else { return false }
    return selections.keys.allSatisfy(isComplete)
  }

  func isComplete(_ source: MCPSource) -> Bool {
    guard let selection = selections[source] else { return true }
    let fields = Set(LiveScopedReaders.fields(for: source))
    guard source.isExpanded, !selection.resourceIDs.isEmpty, !selection.exceedsLimit(for: source),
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

extension AssistantDraft {
  func maximum(_ source: MCPSource, grant: CloudAuthorizedGrant?) -> SourceAccess {
    guard LiveScopedReaders.isSupportedInBuild(source) else { return .off }
    guard let grant, grant.pendingApproval else { return .full }
    guard grant.requestedSources.contains(source) else { return .off }
    return grant.requestedContentSources.contains(source) ? .full : .search
  }

  func additionalApproval(for grant: CloudAuthorizedGrant) -> Bool {
    !enabled.isSubset(of: grant.requestedSources)
      || !contentSources.isSubset(of: grant.requestedContentSources)
  }

  func permitted(for grant: CloudAuthorizedGrant, policy: MCPPolicySnapshot) -> Bool {
    guard isValid, legacy.isSubset(of: grant.requestedSources.intersection(policy.remote)) else {
      return false
    }
    return !grant.pendingApproval || !additionalApproval(for: grant)
  }

  func bulkSources(grant: CloudAuthorizedGrant?, policy: MCPPolicySnapshot) -> Set<MCPSource> {
    let eligible = grant == nil ? policy.supportedLocalSources : policy.supportedRemoteSources
    return eligible.filter { source in
      if source.isExpanded { return maximum(source, grant: grant) != .off }
      return grant?.requestedSources.contains(source) == true
    }
  }

  mutating func setAll(_ enabled: Bool, grant: CloudAuthorizedGrant?, policy: MCPPolicySnapshot) {
    guard enabled else {
      selections.removeAll()
      if grant != nil { legacy.removeAll() }
      return
    }
    for source in bulkSources(grant: grant, policy: policy) {
      if source.isExpanded {
        if level(source) == .off { set(.search, for: source) }
      } else {
        legacy.insert(source)
      }
    }
  }

  // Only the individual pickers can add a source above the current Mac or cloud
  // setting. No resources, categories, photo previews or other grants are inferred.
  func prepare(_ policy: inout MCPPolicySnapshot, remote: Bool) throws {
    guard isValid else { throw MCPErrorPayload.sourceDenied() }
    for id in selections[.folders]?.resourceIDs ?? [] {
      guard policy.folderBookmarks[id] == nil else { continue }
      guard let data = addedFolders[id], !data.isEmpty else { throw MCPErrorPayload.sourceDenied() }
      policy.folderBookmarks[id] = data
    }
    policy.local.formUnion(selections.keys)
    policy.localContentSources.formUnion(contentSources)
    if remote {
      policy.remote.formUnion(selections.keys)
      policy.remoteContentSources.formUnion(contentSources)
    }
  }
}

enum CloudAssistantSave {
  case saved
  case retry(MCPPolicySnapshot, String)
  case changed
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
    return grant.sources.filter {
      LiveScopedReaders.isSupportedInBuild($0) && policy.isAllowed(source: $0, for: grant.caller)
    }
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
      .intersection(LiveScopedReaders.supportedSources)
  }

  func saveLocal(
    _ draft: AssistantDraft, harness: HarnessID, identity: MCPAssistantIdentity,
    original: MCPPolicySnapshot
  ) -> Bool {
    guard draft.isValid, localIdentity(for: harness) == identity, policyStore.reload() == original
    else {
      mcpErrorMessage =
        "The client or permissions changed. Reopen this assistant and review your choices."
      return false
    }
    do {
      policy = try policyStore.update { try draft.prepare(&$0, remote: false) }
      if policy.policyVersion != original.policyVersion {
        Task {
          await pushPolicyVersionToTunnel(policy.policyVersion)
          await syncRemotePolicyIfBound()
        }
      }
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
    _ draft: AssistantDraft, grant: CloudAuthorizedGrant, original: MCPPolicySnapshot
  ) async -> CloudAssistantSave {
    guard let deviceID = cloudState.deviceId, grant.isActive(on: deviceID, at: Date()),
      grants.contains(grant), !isCloudBusy, policyStore.reload() == original,
      draft.permitted(for: grant, policy: original)
    else { return .changed }
    isCloudBusy = true
    defer { isCloudBusy = false }
    let endpoint = activeEndpointResolution.apiOrigin
    do {
      // Suspend these reads first. No older selection can take effect during a retry.
      policy = try policyStore.setSelections([:], for: grant.identity)
      policy = try policyStore.update { try draft.prepare(&$0, remote: true) }
    } catch {
      return .retry(policy, "Couldn’t save on this Mac. Check your choices and try again.")
    }
    let cleared = policy
    func current() -> Bool {
      !isTornDown && cloudState.deviceId == deviceID
        && activeEndpointResolution.apiOrigin == endpoint
        && grant.isActive(on: deviceID, at: Date()) && grants.contains(grant)
        && policyStore.reload() == cleared && policy == cleared
    }
    if cleared.policyVersion != original.policyVersion {
      await pushPolicyVersionToTunnel(cleared.policyVersion)
    }
    if cloudAccessSync != .idle || cleared.policyVersion != original.policyVersion
      || !CloudAccessSync.matches(cleared, deviceID: deviceID, slots: slots)
    {
      guard current() else { return .changed }
      let synced = await syncRemotePolicyIfBound()
      guard current() else { return .changed }
      if !synced {
        return .retry(cleared, cloudAccessSync.explanation + " Your choices are still here.")
      }
    }
    do {
      let result = try await CloudAccessSync.withRetry(current: current) {
        try await self.cloudClient.updateGrant(
          deviceId: deviceID, grantId: grant.grantId, grantRevision: grant.grantRevision,
          catalogRevision: draft.catalog.rawValue, sources: draft.enabled,
          contentSources: draft.contentSources,
          approveAdditionalSources: draft.additionalApproval(for: grant))
      }
      guard current(), result.isActive(on: deviceID, at: Date()),
        result.grantId == grant.grantId, result.clientId == grant.clientId,
        result.grantRevision == grant.grantRevision + 1,
        result.sources == draft.enabled, result.contentSources == draft.contentSources,
        !result.allowsPhotoPreview || grant.allowsPhotoPreview,
        result.catalogRevision == draft.catalog.rawValue, !result.pendingApproval,
        let index = grants.firstIndex(of: grant)
      else { return .changed }
      grants[index] = result
      policy = try policyStore.setSelections(
        draft.selections, for: grant.identity, grantRevision: result.grantRevision)
      cloudStatusMessage = "Saved access for \(result.connectionLabel)."
      cloudErrorMessage = nil
      return .saved
    } catch CloudBridgeError.staleGrantRevision {
      return .changed
    } catch {
      guard current() else { return .changed }
      let unavailable = error as? CloudBridgeError == .grantNotFound
      let status = CloudAccessSync.failure(error, expanded: draft.catalog == .expanded)
      let message =
        unavailable
        ? "Cloud Bridge can’t update this connection yet. You can try again later."
        : status.explanation
      return .retry(
        cleared, message + " Your choices are still here. New sources stay off until saved.")
    }
  }
}
