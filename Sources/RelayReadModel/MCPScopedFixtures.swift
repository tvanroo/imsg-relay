import Foundation

/// Synthetic-only reader fixtures. Metadata is always separate from the optional text.
public struct FixtureScopedRecord: Codable, Equatable, Sendable {
  public let source: MCPSource
  public let key: String
  public let resourceID: String
  public let title: String
  public let field: String?
  public let timestamp: Date?
  public let payload: NormalizedSourceRecord.Payload

  public init(
    source: MCPSource, key: String, resourceID: String, title: String, field: String? = nil,
    timestamp: Date? = nil, payload: NormalizedSourceRecord.Payload
  ) {
    self.source = source
    self.key = key
    self.resourceID = resourceID
    self.title = title
    self.field = field
    self.timestamp = timestamp
    self.payload = payload
  }

  fileprivate func project(_ request: MCPScopedReadRequest) -> NormalizedSourceRecord? {
    let selection = request.selection
    guard request.source == source, selection.resourceIDs.contains(resourceID),
      field.map(selection.fields.contains) ?? true
    else { return nil }
    let title = ReaderPrivacy.clean(title)
    guard !title.isEmpty else { return nil }
    let full = selection.canReadContent
    func text(_ value: String?, _ field: String? = nil) -> String? {
      guard full, field.map(selection.fields.contains) ?? true else { return nil }
      return value.map(ReaderPrivacy.clean)
    }
    let filtered: NormalizedSourceRecord.Payload
    let search: [String?]
    switch payload {
    case .safari(let kind, let domain, let url, let date):
      filtered = .safari(kind: kind, domain: domain, sanitizedURL: text(url), lastVisitedAt: date)
      search = [kind, domain]
    case .callHistory(
      let service, let direction, let outcome, let seconds, let name, let transcript):
      let participant = request.contactsAllowed ? name : "Masked"
      let body = text(transcript, "voicemail")
      filtered = .callHistory(
        service: service, direction: direction, outcome: outcome, durationSeconds: seconds,
        participant: participant, voicemailText: body)
      search = [participant, service, direction, outcome, body]
    case .whatsapp(let kind, let sender, let direction, let message):
      filtered = .whatsapp(
        chatKind: kind, sender: sender, direction: direction, text: text(message))
      search = [sender, text(message)]
    case .mail(let sender, let mailbox, let body, let available):
      filtered = .mail(
        from: sender, mailbox: mailbox, bodyText: available ? text(body) : nil,
        bodyAvailable: full && available)
      search = [sender, mailbox, available ? text(body) : nil]
    case .podcasts(let show, let date, let seconds, let saved, let queue, let transcript):
      let playback = selection.fields.contains("playback")
      let body = text(transcript, "transcripts")
      filtered = .podcasts(
        show: show, lastPlayedAt: playback ? date : nil, positionSeconds: playback ? seconds : nil,
        saved: selection.fields.contains("saved") ? saved : nil,
        queuePosition: selection.fields.contains("queue") ? queue : nil, transcriptText: body)
      search = [show, body]
    case .books(let author, let kind, let highlight, let note, let chapter):
      filtered = .books(
        author: author, kind: kind, highlight: text(highlight, "highlights"),
        note: text(note, "notes"), chapter: chapter)
      search = [author, kind, text(highlight, "highlights"), text(note, "notes")]
    case .folders(let format, let body, let pages):
      filtered = .folders(format: format, text: text(body), pageRange: full ? pages : nil)
      search = [format, text(body)]
    default: return nil
    }
    return NormalizedSourceRecord(
      source: source, rawRecordKey: key, timestamp: timestamp, title: title,
      snippet: "", hasPreview: false,
      searchableFields: search.compactMap { $0 }.map(ReaderPrivacy.clean),
      payload: filtered, resourceID: resourceID)
  }
}

struct ScopedFixtureReader: MCPScopedSourceReading {
  private struct Partition: Hashable {
    let resource: String
    let field: String?
  }

  private let partitions: [Partition: [FixtureScopedRecord]]
  private let keys: [String: [FixtureScopedRecord]]
  private let snapshot = UUID().uuidString

  init(records: [FixtureScopedRecord]) {
    partitions = Dictionary(grouping: records) {
      Partition(resource: $0.resourceID, field: $0.field)
    }
    keys = Dictionary(grouping: records, by: \.key)
  }

  func status() async -> TCCAuthorizationStatus { .authorized }

  func page(_ request: MCPScopedReadRequest) async throws -> MCPScopedPage {
    try request.checkDeadline()
    guard request.snapshot == nil || request.snapshot == snapshot,
      let offset = Int(request.cursor ?? "0"), offset >= 0
    else { throw MCPErrorPayload.cursorInvalid() }
    var remainingSkip = offset
    var examined = 0
    var result: [NormalizedSourceRecord] = []
    let fields: [String?] = [nil] + request.selection.fields.sorted().map(Optional.some)
    for id in request.selection.resourceIDs.sorted() {
      try request.checkDeadline()
      for field in fields {
        guard let rows = partitions[Partition(resource: id, field: field)] else { continue }
        if remainingSkip >= rows.count {
          remainingSkip -= rows.count
          continue
        }
        for row in rows.dropFirst(remainingSkip) {
          try request.checkDeadline()
          if examined == 250 || result.count == request.limit {
            return MCPScopedPage(
              records: result, nextCursor: String(offset + examined), snapshot: snapshot)
          }
          examined += 1
          guard let record = row.project(request),
            request.query.map(record.matchesLiteralQuery) ?? true
          else { continue }
          result.append(record)
        }
        remainingSkip = 0
      }
    }
    guard remainingSkip == 0 else { throw MCPErrorPayload.cursorInvalid() }
    return MCPScopedPage(records: result, nextCursor: nil, snapshot: snapshot)
  }

  func read(rawRecordKey: String, request: MCPScopedReadRequest) async throws
    -> NormalizedSourceRecord?
  {
    try request.checkDeadline()
    guard request.selection.canReadContent, let rows = keys[rawRecordKey], rows.count == 1 else {
      return nil
    }
    return rows.first?.project(request)
  }
}
