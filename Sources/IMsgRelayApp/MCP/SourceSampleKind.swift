import RelayReadModel

/// Every local sample is a subset of one previously approved resource. No content or
/// contact lookup is needed for metadata, playback position or saved state.
enum SourceSampleKind: String, Sendable, Hashable {
  case metadata = "Metadata"
  case item = "Full content"
  case caller = "Caller name"
  case voicemail = "Voicemail text"
  case playback = "Playback position"
  case saved = "Saved state"
  case transcript = "Cached transcript"
  case library = "Book title"
  case highlights = "Highlight"
  case notes = "Note"

  static func options(
    for source: MCPSource, selection: MCPResourceSelection, resource: MCPReaderResource,
    contactsAllowed: Bool
  ) -> [Self] {
    guard source.isExpanded, selection.resourceIDs.contains(resource.id) else { return [] }
    let fields = selection.fields
    var choices: [Self] = []
    switch source {
    case .books:
      if fields.contains("library") { choices.append(.library) }
      if resource.requiredField == "library" { return choices }
      if fields.contains("highlights") { choices.append(.highlights) }
      if fields.contains("notes") { choices.append(.notes) }
    case .podcasts:
      if fields.contains("playback") { choices.append(.playback) }
      if fields.contains("saved") { choices.append(.saved) }
      if !choices.isEmpty, selection.canReadContent, fields.contains("transcripts") {
        choices.append(.transcript)
      }
    case .callHistory:
      guard !fields.isDisjoint(with: ["incoming", "outgoing"]) else { return [] }
      choices.append(.metadata)
      if contactsAllowed { choices.append(.caller) }
      if selection.canReadContent, resource.id == "phone",
        fields.isSuperset(of: ["incoming", "voicemail"])
      {
        choices.append(.voicemail)
      }
    case .safari:
      guard let field = resource.requiredField, fields.contains(field) else { return [] }
      fallthrough
    default:
      choices.append(.metadata)
      if selection.canReadContent { choices.append(.item) }
    }
    return choices
  }

  func scope(
    source: MCPSource, selection: MCPResourceSelection, resource: MCPReaderResource,
    contactsAllowed: Bool
  ) -> MCPResourceSelection? {
    guard
      Self.options(
        for: source, selection: selection, resource: resource, contactsAllowed: contactsAllowed
      ).contains(self)
    else { return nil }
    var scope = MCPResourceSelection(resourceIDs: [resource.id])
    if source == .folders {
      guard let data = selection.bookmarks[resource.id] else { return nil }
      scope.bookmarks = [resource.id: data]
    }
    switch self {
    case .caller, .metadata, .item:
      if source == .safari, let category = resource.requiredField { scope.fields = [category] }
      if source == .callHistory {
        scope.fields = selection.fields.intersection(["incoming", "outgoing"])
      }
    case .voicemail: scope.fields = ["incoming", "voicemail"]
    case .library: scope.fields = ["library"]
    case .notes: scope.fields = ["notes"]
    case .highlights: scope.fields = ["highlights"]
    case .saved: scope.fields = ["saved"]
    case .playback: scope.fields = ["playback"]
    case .transcript:
      scope.fields = selection.fields.intersection(["playback", "saved", "transcripts"])
    }
    scope.canReadContent =
      selection.canReadContent
      && [.item, .voicemail, .transcript, .notes, .highlights].contains(self)
    return scope
  }
}
