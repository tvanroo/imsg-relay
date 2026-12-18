import RelayMCP
import RelayReadModel

/// A snapshot of the exact resources available at review time. Titles and IDs stay on this Mac.
struct PairingSelection: Equatable {
  var preset: AssistantPermissionPreset = .readOnly
  var excluded = Set<MCPSource>()
  var catalog: [MCPSource: [MCPReaderResource]]?
  var available: Set<MCPSource> = []

  var customAccess: CloudDirectAccess?

  static func starting(
    from draft: DirectPairingDraft?, policy: MCPPolicySnapshot, sources: Set<MCPSource>
  ) -> Self {
    var selection = Self(preset: draft?.selectedPreset(in: policy) ?? .readOnly, available: sources)
    if let draft, draft.isCustomized(in: policy) {
      selection.customAccess = draft.access
      selection.excluded = sources.subtracting(draft.access.sources)
    }
    return selection
  }

  static func load(_ sources: Set<MCPSource>, policy: MCPPolicySnapshot) async
    -> [MCPSource: [MCPReaderResource]]
  {
    var result: [MCPSource: [MCPReaderResource]] = [:]
    let readers = LiveScopedReaders.make()
    for source in sources where source.isExpanded {
      guard !Task.isCancelled else { return [:] }
      if source == .folders {
        result[source] = await FolderChoice.choices(policy.folderBookmarks).filter(\.available).map
        {
          MCPReaderResource(id: $0.id, title: $0.title)
        }
      } else if let reader = readers[source] {
        result[source] = try? await reader.resources()
      }
    }
    return result
  }

  func decision(for request: CloudPairingRequest, policy: MCPPolicySnapshot) -> PairingDecision? {
    guard let catalog else { return nil }
    let eligible = available.intersection(request.requestedSources).intersection(
      policy.supportedRemoteSources)
    var draft = AssistantDraft()
    var unavailable = Set<MCPSource>()
    for source in eligible {
      guard source.isExpanded else {
        if !excluded.contains(source) { draft.legacy.insert(source) }
        continue
      }
      let items = catalog[source] ?? []
      let full =
        preset == .fullAccess && request.requestedContentSources.contains(source)
        && policy.remoteContentSources.contains(source)
        && policy.localContentSources.contains(source)
      var fields = Set(LiveScopedReaders.fields(for: source))
      if !full { fields.subtract(["voicemail", "transcripts"]) }
      if source == .safari { fields.formIntersection(items.compactMap(\.requiredField)) }
      draft.selections[source] = MCPResourceSelection(
        resourceIDs: Set(items.map(\.id)), fields: fields, canReadContent: full)
      if !draft.isComplete(source) { unavailable.insert(source) }
      if unavailable.contains(source) || excluded.contains(source) {
        draft.selections[source] = nil
      }
    }
    let preview =
      (customAccess?.preview ?? preset.allowsPreviews) && request.requestsPhotoPreview
      && policy.photoPreviewAllowed
      && !draft.enabled.isDisjoint(with: [.photos, .immich])
    let access = CloudPairingAccess(
      sources: draft.enabled, contentSources: draft.contentSources,
      preview: preview,
      assistantSend: (customAccess?.assistantSend ?? preset.allowsSending)
        && request.requestsAssistantSend,
      assistantReceive: (customAccess?.assistantReceive ?? preset.allowsReceiving)
        && request.requestsAssistantReceive)
    return PairingDecision(access: access, selections: draft.selections, unavailable: unavailable)
  }
}

struct PairingDecision: Equatable {
  let access: CloudPairingAccess
  let selections: [MCPSource: MCPResourceSelection]
  let unavailable: Set<MCPSource>

  var canApprove: Bool {
    !access.sources.isEmpty || access.assistantSend || access.assistantReceive
  }
}
