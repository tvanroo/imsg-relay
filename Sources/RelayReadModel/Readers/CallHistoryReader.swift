import Foundation

struct CallHistoryReader: SQLiteAccessProbing {
  private let url: URL
  private let supportsPlatform: Bool
  private let contacts: CallHistoryContacts
  private let voicemail: CallHistoryVoicemail

  init() {
    self.init(
      url: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/CallHistoryDB/CallHistory.storedata"),
      contacts: .live, voicemail: .live,
      supportsPlatform: [14, 15, 26, 27].contains(
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion))
  }

  init(
    url: URL, contacts: CallHistoryContacts = .disabled,
    voicemail: CallHistoryVoicemail = .disabled,
    supportsPlatform: Bool = true
  ) {
    self.url = url
    self.supportsPlatform = supportsPlatform
    self.contacts = contacts
    self.voicemail = voicemail
  }

  func probeAccess(for selection: MCPResourceSelection?) async throws -> TCCAuthorizationStatus {
    guard supportsPlatform, selection.map(Self.valid) ?? true else { return .restricted }
    let status = ReaderPrivacy.status([url])
    guard status == .authorized else { return status }
    _ = try await resources()
    return .authorized
  }

  func resources() async throws -> [MCPReaderResource] {
    guard supportsPlatform else { throw ReaderError.unsupported }
    _ = try CallHistoryStore(url, deadline: .now.advanced(by: .milliseconds(200)))
    return [
      MCPReaderResource(id: "phone", title: "Phone"),
      MCPReaderResource(id: "facetime", title: "FaceTime"),
    ]
  }

  func page(_ request: MCPScopedReadRequest) async throws -> MCPScopedPage {
    let snapshot = try begin(request)
    guard (1...25).contains(request.limit) else { throw ReaderError.invalid }
    if request.cursor != nil && request.snapshot != snapshot {
      throw MCPErrorPayload.cursorInvalid()
    }

    let database = try CallHistoryStore(url, deadline: request.deadline)
    let resolveNames = request.contactsAllowed && contacts.authorized()
    let voicemailAllowed =
      request.selection.canReadContent && request.selection.fields.contains("voicemail")
    let window = resolveNames || voicemailAllowed ? 25 : 250
    let rows = try database.rows(request, limit: window)
    var cache = [String: String]()
    let candidates = try rows.map { row -> (CallHistoryPosition, Call?) in
      let position = try CallHistoryPosition(row)
      return (position, Call(row: row, position: position))
    }
    // Read identities only, never transcript or audio, to make the voicemail
    // label searchable under the explicit full-content voicemail permission.
    let links = try identities(candidates.compactMap { $0.1 }, database: database, request: request)
    var records = [NormalizedSourceRecord]()
    var included = [String: String]()
    var cursor: String?

    for (offset, candidate) in candidates.enumerated() {
      try request.checkDeadline()
      let position = candidate.0
      cursor = offset + 1 < rows.count || rows.count == window ? position.value : nil
      guard var call = candidate.1 else { continue }
      if resolveNames { resolve(&call, cache: &cache) }
      let record = call.record(message: links[call.id])
      if let query = request.query, !record.matchesLiteralQuery(query) { continue }
      records.append(record)
      included[call.id] = links[call.id]
      if records.count == request.limit { break }
    }
    if !included.isEmpty {
      try request.checkDeadline()
      guard (try? voicemail.identities(Array(included.keys))) == included else {
        throw MCPErrorPayload.consentChanged()
      }
    }
    try finish(request, snapshot: snapshot, usedContacts: resolveNames)
    return MCPScopedPage(records: records, nextCursor: cursor, snapshot: snapshot)
  }

  func read(rawRecordKey: String, request: MCPScopedReadRequest) async throws
    -> NormalizedSourceRecord?
  {
    guard request.selection.canReadContent else { throw MCPErrorPayload.sourceDenied() }
    let snapshot = try begin(request)
    let components = rawRecordKey.split(separator: ":", omittingEmptySubsequences: false)
    guard components.count == 2, let key = Int64(components[0]), key > 0 else { return nil }
    let database = try CallHistoryStore(url, deadline: request.deadline)
    guard let row = try database.rows(request, row: key, limit: 1).first,
      var call = Call(row: row, position: try CallHistoryPosition(row))
    else { return nil }
    let link = try identities([call], database: database, request: request)[call.id]
    guard call.key(link) == rawRecordKey else { return nil }
    let resolveNames = request.contactsAllowed && contacts.authorized()
    var cache = [String: String]()
    if resolveNames { resolve(&call, cache: &cache) }
    var transcript: TruncationResult?
    if let link {
      try request.checkDeadline()
      if let text = try? voicemail.text(call.id, link), text.utf8.count <= 256 * 1024 {
        let clean = ReaderPrivacy.clean(text)
        if clean.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) {
          transcript = truncateUTF8OrChars(clean, maxCharacters: 24_576, maxUTF8Bytes: 24_576)
        }
      }
      guard (try? voicemail.identities([call.id]))?[call.id] == link else { return nil }
    }
    try finish(request, snapshot: snapshot, usedContacts: resolveNames)
    return call.record(message: link, transcript: transcript, detail: true)
  }

  private func begin(_ request: MCPScopedReadRequest) throws -> String {
    try request.checkDeadline()
    guard supportsPlatform else { throw ReaderError.unsupported }
    guard request.source == .callHistory, Self.valid(request.selection) else {
      throw MCPErrorPayload.sourceDenied()
    }
    return try ReaderPrivacy.snapshot([url])
  }

  private static func valid(_ selection: MCPResourceSelection) -> Bool {
    !selection.resourceIDs.isEmpty && selection.resourceIDs.isSubset(of: ["phone", "facetime"])
      && !selection.fields.isDisjoint(with: ["incoming", "outgoing"])
      && selection.fields.isSubset(of: LiveScopedReaders.fields(for: .callHistory))
  }

  private func finish(_ request: MCPScopedReadRequest, snapshot: String, usedContacts: Bool) throws
  {
    guard try ReaderPrivacy.snapshot([url]) == snapshot, !usedContacts || contacts.authorized()
    else {
      throw MCPErrorPayload.consentChanged()
    }
    if usedContacts {
      MCPReadBudget.checks?.requireInput { [contacts] in
        guard contacts.authorized() else { throw MCPErrorPayload.consentChanged() }
      }
    }
    MCPReadBudget.checks?.requireSnapshot([url], matching: snapshot)
    try request.checkDeadline()
  }

  private func resolve(_ call: inout Call, cache: inout [String: String]) {
    guard let handle = call.handle else { return }
    if cache[handle] == nil { cache[handle] = contacts.name(handle) ?? "" }
    if let name = cache[handle], !name.isEmpty { call.name = name }
  }

  private func identities(
    _ calls: [Call], database: CallHistoryStore, request: MCPScopedReadRequest
  ) throws -> [String: String] {
    guard request.selection.canReadContent, request.selection.fields.contains("voicemail") else {
      return [:]
    }
    try request.checkDeadline()
    let candidates = calls.filter(\.hasMessage).map(\.id)
    guard let ids = try? database.unambiguous(candidates), !ids.isEmpty else { return [:] }
    try request.checkDeadline()
    let links = (try? voicemail.identities(ids)) ?? [:]
    return links.filter { ids.contains($0.key) }
  }
}

private struct Call {
  let id: String
  let position: CallHistoryPosition
  let phone: Bool
  let direction: String
  let outcome: String
  let duration: Int
  let handle: String?
  let hasMessage: Bool
  var name: String?

  init?(row: ReaderRow, position: CallHistoryPosition) {
    guard let uuid = row.string("ZUNIQUE_ID"), let identity = UUID(uuidString: uuid),
      uuid == identity.uuidString || uuid == identity.uuidString.lowercased(),
      uuid != "00000000-0000-0000-0000-000000000000",
      let seconds = row.double("ZDURATION"), (0...604800).contains(seconds),
      let type = row.int("ZCALLTYPE"), let outgoing = row.int("ZORIGINATED"),
      let answered = row.int("ZANSWERED")
    else { return nil }
    self.position = position
    id = identity.uuidString
    phone = type == 1
    duration = Int(seconds)
    direction = outgoing == 1 ? "outgoing" : "incoming"
    // Outgoing calls can connect without setting ZANSWERED. Do not infer a
    // missed call from a zero duration or lose fractional connected calls.
    switch (outgoing, answered, seconds > 0) {
    case (0, 1, true): outcome = "answered"
    case (_, _, true): outcome = "connected"
    case (0, 1, false): outcome = "answered elsewhere"
    case (0, 0, false): outcome = "missed"
    case (1, 0, false): outcome = "cancelled"
    default: outcome = "unknown"
    }
    hasMessage = phone && outgoing == 0 && row.int("has_message") == 1
    handle = Self.handle(row.string("handle"))
  }

  private static func handle(_ value: String?) -> String? {
    guard let value, !value.isEmpty, ReaderPrivacy.clean(value) == value else { return nil }
    if value.contains("@") {
      guard value.split(separator: "@", omittingEmptySubsequences: false).count == 2,
        !value.hasPrefix("@"), !value.hasSuffix("@"),
        value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+@._-".contains($0)) })
      else { return nil }
      return value
    }
    let digits = value.hasPrefix("+") ? value.dropFirst() : value[...]
    guard (7...15).contains(digits.count), digits.allSatisfy({ $0.isASCII && $0.isNumber }) else {
      return nil
    }
    return value
  }

  func key(_ message: String?) -> String {
    let hash = ReaderPrivacy.key(
      "call", id, position.value, phone ? "phone" : "facetime", direction, handle ?? "",
      message ?? "")
    return "\(position.row):\(hash)"
  }

  func record(message: String? = nil, transcript: TruncationResult? = nil, detail: Bool = false)
    -> NormalizedSourceRecord
  {
    let service = phone ? "Phone" : "FaceTime"
    let masked =
      handle.map { $0.contains("@") ? "Private address" : "•••" + $0.suffix(2) } ?? "Unknown"
    let summary = name ?? masked
    let label = message == nil ? "" : " · voicemail"
    let contact = detail ? ReaderPrivacy.clean(handle ?? "") : ""
    let participant = contact.isEmpty ? summary : name.map { "\($0) (\(contact))" } ?? contact
    return NormalizedSourceRecord(
      source: .callHistory, rawRecordKey: key(message),
      timestamp: Date(timeIntervalSinceReferenceDate: position.date),
      title: "\(service) · \(summary)", snippet: "\(direction) · \(outcome) · \(duration)s\(label)",
      hasPreview: false, searchableFields: [],
      payload: .callHistory(
        service: service, direction: direction, outcome: outcome, durationSeconds: duration,
        participant: participant, voicemailText: transcript?.text),
      resourceID: phone ? "phone" : "facetime", truncated: transcript?.truncated ?? false)
  }
}
