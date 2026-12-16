import Foundation
import RelayReadModel

/// Two independent resources per source. Selecting one must not let the other
/// influence results, counts or content, even with full content access.
struct CloudScopeFixtures {
  static let sources = Set(MCPSource.allCases.filter(\.isExpanded))
  let included = UUID().uuidString
  let excluded = UUID().uuidString

  private let filters: [MCPSource: String] = [
    .safari: "history", .callHistory: "incoming", .podcasts: "saved", .books: "library",
  ]

  func write(to directory: URL) throws {
    var rows: [FixtureScopedRecord] = []
    for source in Self.sources {
      for resource in [included, excluded] {
        let name = (resource == included ? "visible-" : "excluded-") + source.rawValue
        let marker = "payload-" + name
        let body: NormalizedSourceRecord.Payload
        switch source {
        case .safari:
          body = .safari(
            kind: "history", domain: "example.invalid",
            sanitizedURL: "https://example.invalid/" + marker, lastVisitedAt: nil)
        case .callHistory:
          body = .callHistory(
            service: "Phone", direction: "incoming", outcome: "missed",
            durationSeconds: 1, participant: "HiddenCaller", voicemailText: marker)
        case .whatsapp:
          body = .whatsapp(
            chatKind: "direct", sender: "Fixture", direction: "incoming", text: marker)
        case .mail:
          body = .mail(from: "Fixture", mailbox: "Inbox", bodyText: marker, bodyAvailable: true)
        case .podcasts:
          body = .podcasts(
            show: "Fixture", lastPlayedAt: nil, positionSeconds: 24,
            saved: true, queuePosition: 2, transcriptText: marker)
        case .books:
          body = .books(
            author: "Fixture", kind: "book", highlight: marker,
            note: "RestrictedNote", chapter: nil)
        case .folders:
          body = .folders(format: "txt", text: marker, pageRange: nil)
        default: throw CocoaError(.featureUnsupported)
        }
        rows.append(
          FixtureScopedRecord(
            source: source, key: "synthetic-key-" + name, resourceID: resource, title: name,
            field: filters[source], payload: body))
      }
    }
    try JSONEncoder().encode(rows).write(to: directory.appendingPathComponent("scoped.json"))
  }

  func selections(full: Bool) -> [MCPSource: MCPResourceSelection] {
    var result: [MCPSource: MCPResourceSelection] = [:]
    for source in Self.sources {
      var fields = Set([filters[source]].compactMap { $0 })
      if source == .books { fields.insert("highlights") }
      if full && source == .callHistory { fields.insert("voicemail") }
      if full && source == .podcasts { fields.insert("transcripts") }
      result[source] = MCPResourceSelection(
        resourceIDs: [included], fields: fields, canReadContent: full)
    }
    return result
  }
}
