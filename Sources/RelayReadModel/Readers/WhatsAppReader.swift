import Foundation

/// The app may change how protected messages are encoded without changing the names of
/// the tables. A recognized filename or a join that happens to work is insufficient.
struct WhatsAppReader: SQLiteAccessProbing {
  private let url: URL
  private let appInfo: URL
  private let verifiedLayouts: Set<String>

  // Admit a fingerprint here only after checking the flag combinations in WhatsAppStore
  // against isolated Desktop samples, including locked, disappearing and revoked items.
  // Third-party descriptions of the Core Data tables alone cannot establish these rules.
  static let productionLayouts: Set<String> = []

  init(
    url: URL? = nil,
    appInfo: URL = URL(fileURLWithPath: "/Applications/WhatsApp.app/Contents/Info.plist"),
    verifiedLayouts: Set<String> = WhatsAppReader.productionLayouts
  ) {
    self.appInfo = appInfo
    self.url =
      url
      ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
        "Library/Group Containers/group.net.whatsapp.WhatsApp.shared/ChatStorage.sqlite")
    self.verifiedLayouts = verifiedLayouts
  }

  // An unverified build needs no access to the customer's files, even for Check Setup.
  private func requireLayoutSupport() throws {
    guard !verifiedLayouts.isEmpty else { throw ReaderError.unsupported }
  }

  func probeAccess(for selection: MCPResourceSelection?) async throws -> TCCAuthorizationStatus {
    try requireLayoutSupport()
    if selection?.exceedsLimit(for: .whatsapp) == true { return .restricted }
    let status = ReaderPrivacy.status([url])
    guard status == .authorized else { return status }
    _ = try open()
    return .authorized
  }

  private func open(deadline: ContinuousClock.Instant = .now.advanced(by: .milliseconds(200)))
    throws -> WhatsAppStore
  {
    let db = try ReadOnlyStore(url, deadline: deadline)
    return try WhatsAppStore(db, appInfo: appInfo, verifiedLayouts: verifiedLayouts)
  }

  func resources() async throws -> [MCPReaderResource] {
    try requireLayoutSupport()
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(900))
    let before = try ReaderPrivacy.snapshot([url, appInfo])
    let store = try open(deadline: deadline)
    let resources = try store.chats(deadline: deadline).map {
      MCPReaderResource(id: $0.id, title: $0.title)
    }
    try checkSnapshot(before)
    guard ContinuousClock.now < deadline else { throw ReaderError.busy }
    return resources
  }

  private func checkSnapshot(_ before: String) throws {
    try Task.checkCancellation()
    guard try ReaderPrivacy.snapshot([url, appInfo]) == before else { throw ReaderError.busy }
  }

  private func checkScope(_ request: MCPScopedReadRequest) throws {
    guard request.source == .whatsapp, !request.selection.resourceIDs.isEmpty else {
      throw ReaderError.denied
    }
    guard !request.selection.exceedsLimit(for: .whatsapp) else { throw ReaderError.tooLarge }
  }

  private func selected(_ request: MCPScopedReadRequest) throws -> (
    WhatsAppStore, [Int64: WhatsAppChat]
  ) {
    try request.checkDeadline()
    let ids = request.selection.resourceIDs
    let store = try open(deadline: request.deadline)
    var selected = [Int64: WhatsAppChat]()
    for chat in try store.chats(ids, deadline: request.deadline) where ids.contains(chat.id) {
      selected[chat.key] = chat
    }
    return (store, selected)
  }

  func page(_ request: MCPScopedReadRequest) async throws -> MCPScopedPage {
    try request.checkDeadline()
    try requireLayoutSupport()
    try checkScope(request)
    let snapshot = try ReaderPrivacy.snapshot([url, appInfo])
    if let expected = request.snapshot, expected != snapshot {
      throw MCPErrorPayload.cursorInvalid()
    }
    var after: WhatsAppPosition?
    if let token = request.cursor {
      guard request.snapshot != nil, token.utf8.count < 128,
        let data = Data(base64Encoded: token),
        let position = try? JSONDecoder().decode(WhatsAppPosition.self, from: data),
        position.date.isFinite, position.key > 0
      else { throw MCPErrorPayload.cursorInvalid() }
      after = position
    }

    let (store, chats) = try selected(request)
    let rows = try store.messages(
      chats: chats, names: request.contactsAllowed,
      includeText: request.selection.canReadContent && request.query != nil,
      after: after)
    var records = [NormalizedSourceRecord]()
    var next: String?
    for (index, row) in rows.enumerated() {
      try request.checkDeadline()
      if let record = Self.record(row, chats: chats),
        request.query.map({ record.matchesLiteralQuery($0) }) ?? true
      {
        records.append(record)
      }
      if records.count == request.limit || index == 249 {
        if index < rows.count - 1 || rows.count == 250 {
          guard let date = row.double("ZMESSAGEDATE"), let key = row.int("Z_PK") else {
            throw ReaderError.invalid
          }
          next = try JSONEncoder().encode(WhatsAppPosition(date: date, key: key))
            .base64EncodedString()
        }
        break
      }
    }
    MCPReadBudget.checks?.requireSnapshot([url, appInfo], matching: snapshot)
    try checkSnapshot(snapshot)
    try request.checkDeadline()
    return MCPScopedPage(records: records, nextCursor: next, snapshot: snapshot)
  }

  func read(rawRecordKey: String, request: MCPScopedReadRequest) async throws
    -> NormalizedSourceRecord?
  {
    try request.checkDeadline()
    try requireLayoutSupport()
    guard request.source == .whatsapp, request.selection.canReadContent,
      let key = WhatsAppStore.localKey(rawRecordKey)
    else { return nil }
    try checkScope(request)
    let before = try ReaderPrivacy.snapshot([url, appInfo])
    let (store, chats) = try selected(request)
    let rows = try store.messages(
      chats: chats, names: request.contactsAllowed, includeText: true, exact: key)
    guard rows.count == 1, let row = rows.first, let record = Self.record(row, chats: chats),
      record.rawRecordKey == rawRecordKey
    else { return nil }
    MCPReadBudget.checks?.requireSnapshot([url, appInfo], matching: before)
    try checkSnapshot(before)
    try request.checkDeadline()
    return record
  }

  private static func record(_ row: ReaderRow, chats: [Int64: WhatsAppChat])
    -> NormalizedSourceRecord?
  {
    guard let key = row.int("Z_PK"), let chatKey = row.int("ZCHATSESSION"),
      let chat = chats[chatKey], let stanza = row.string("ZSTANZAID"),
      let date = row.double("ZMESSAGEDATE"), date.isFinite, let sent = row.int("ZISFROMME")
    else { return nil }
    let identity = ReaderPrivacy.key(chat.id, stanza, String(date.bitPattern), String(sent))
    let direction = sent == 1 ? "outgoing" : "incoming"
    // ZPUSHNAME can hold encoded metadata. No JID or push-name fallback.
    let member = row.string("member").flatMap(Self.displayName)
    let sender = sent == 1 ? "Me" : (chat.group ? member ?? "Group member" : chat.title)
    let text = row.string("body").map(Self.cleanedText)
    let body = text?.isEmpty == false ? text : nil
    return NormalizedSourceRecord(
      source: .whatsapp, rawRecordKey: "\(key)-\(identity)",
      timestamp: Date(timeIntervalSinceReferenceDate: date),
      title: chat.title, snippet: sender, hasPreview: false,
      searchableFields: [sender] + [body].compactMap { $0 },
      payload: .whatsapp(
        chatKind: chat.group ? "group" : "direct", sender: sender,
        direction: direction, text: body), resourceID: chat.id)
  }

  static func displayName(_ raw: String) -> String? {
    let name = cleanedText(raw)
    guard !name.isEmpty, name.contains(where: { $0.isLetter }) else { return nil }
    return name
  }

  static func cleanedText(_ text: String) -> String {
    let clean = ReaderPrivacy.clean(text)
    // Check encoded handles in every visible field. Preserve literal percent signs
    // while checking escapes, and return the original cleaned text for display.
    var candidate = clean
    for depth in 0...2 {
      let lower = candidate.lowercased()
      if ["@s.whatsapp.net", "@g.us", "@lid", "@broadcast", "@newsletter"].contains(
        where: lower.contains)
      {
        return ""
      }
      guard candidate.contains("%") else { return clean }
      let escaped = candidate.replacingOccurrences(
        of: #"%(?![A-Fa-f0-9]{2})"#, with: "%25", options: .regularExpression)
      guard let decoded = escaped.removingPercentEncoding else { return "" }
      guard decoded != candidate else { return clean }
      guard depth < 2 else { return "" }
      candidate = ReaderPrivacy.clean(decoded)
      guard !candidate.isEmpty else { return "" }
    }
    return ""
  }
}

private struct WhatsAppPosition: Codable {
  let date: Double
  let key: Int64
}

private struct WhatsAppChat {
  let key: Int64
  let id: String
  let title: String
  let group: Bool
}

extension WhatsAppReader {
  /// Local, schema-only identifier. Excludes store UUIDs, chat identifiers and content.
  static func fingerprint(_ db: ReadOnlyStore, appInfo: URL) throws -> String {
    let info = try ReaderPrivacy.data(appInfo, maxBytes: 1_048_576)
    guard
      let bundle = try? PropertyListSerialization.propertyList(from: info, format: nil)
        as? [String: Any],
      bundle["CFBundleIdentifier"] as? String == "net.whatsapp.WhatsApp",
      let build = bundle["CFBundleVersion"] as? String, !build.isEmpty
    else { throw ReaderError.unsupported }
    // Metadata must be a stored table, not a view or generated expression.
    try db.require("Z_METADATA", columns: ["Z_VERSION", "Z_UUID", "Z_PLIST"])
    let system = ProcessInfo.processInfo.operatingSystemVersion
    let definitions = try db.rows(
      """
      SELECT name, sql FROM sqlite_schema
      WHERE type = 'table' AND name COLLATE NOCASE IN ('ZWACHATSESSION','ZWAMESSAGE','ZWAGROUPMEMBER','Z_METADATA')
      ORDER BY name LIMIT 4
      """)
    let tables = definitions.compactMap { $0.string("sql") }
    let names = Set(definitions.compactMap { $0.string("name")?.uppercased() })
    guard names.isSuperset(of: ["Z_METADATA", "ZWACHATSESSION", "ZWAMESSAGE"]),
      tables.count == definitions.count
    else { throw ReaderError.unsupported }
    let metadata = try db.rows(
      """
      SELECT Z_VERSION, CASE WHEN length(Z_PLIST) BETWEEN 1 AND 65536 THEN Z_PLIST END AS Z_PLIST
      FROM Z_METADATA LIMIT 2
      """)
    guard metadata.count == 1, let version = metadata.first?.int("Z_VERSION"),
      let data = metadata.first?.data("Z_PLIST"),
      let plist = try? PropertyListSerialization.propertyList(from: data, format: nil)
        as? [String: Any],
      let models = plist["NSStoreModelVersionHashes"] as? [String: Data], !models.isEmpty
    else { throw ReaderError.unsupported }
    let hashes = models.map { ReaderPrivacy.key($0.key, $0.value.base64EncodedString()) }.sorted()
    return ReaderPrivacy.key(
      String(system.majorVersion), build, String(db.userVersion), String(version),
      tables.joined(separator: "\n"), hashes.joined())
  }
}

private struct WhatsAppStore {
  let db: ReadOnlyStore
  let uuid: String
  let eligibleMessage: String
  let hasMembers: Bool

  // A single stable integer key is required for chat selection, message seek and sender joins.
  private static func requirePrimaryKey(_ table: String, in db: ReadOnlyStore) throws {
    let primary = try db.rows(
      "SELECT name,type FROM pragma_table_info(?) WHERE pk>0 LIMIT 2", [.text(table)])
    guard primary.count == 1, primary.first?.string("name") == "Z_PK",
      primary.first?.string("type")?.uppercased() == "INTEGER"
    else { throw ReaderError.unsupported }
  }

  init(_ db: ReadOnlyStore, appInfo: URL, verifiedLayouts: Set<String>) throws {
    let fingerprint = try WhatsAppReader.fingerprint(db, appInfo: appInfo)
    guard verifiedLayouts.contains(fingerprint) else { throw ReaderError.unsupported }
    try db.require(
      "ZWACHATSESSION",
      columns: [
        "Z_PK", "ZSESSIONTYPE", "ZCONTACTJID", "ZPARTNERNAME", "ZREMOVED", "ZHIDDEN", "ZFLAGS",
      ])
    try db.require(
      "ZWAMESSAGE",
      columns: [
        "Z_PK", "ZCHATSESSION", "ZMESSAGEDATE", "ZSTANZAID", "ZISFROMME", "ZTEXT",
        "ZMESSAGETYPE", "ZMEDIAITEM", "ZMESSAGESTATUS", "ZFLAGS", "ZPARENTMESSAGE",
      ])
    let metadata = try db.rows("SELECT Z_UUID FROM Z_METADATA LIMIT 2")
    try Self.requirePrimaryKey("ZWACHATSESSION", in: db)
    try Self.requirePrimaryKey("ZWAMESSAGE", in: db)
    guard metadata.count == 1, let id = metadata.first?.string("Z_UUID"),
      let uuid = UUID(uuidString: id),
      try db.hasIndex("ZWAMESSAGE", prefix: ["ZCHATSESSION", "ZMESSAGEDATE"])
    else { throw ReaderError.unsupported }
    self.db = db
    self.uuid = uuid.uuidString
    // Reject any additional flag bits and NULL or unknown states. Deleted rows, edits,
    // timers, view-once messages, quotes and media never contribute to chat discovery.
    let columns = try db.columns("ZWAMESSAGE")
    hasMembers = columns.contains("ZGROUPMEMBER")
    if hasMembers {
      try db.require(
        "ZWAGROUPMEMBER", columns: ["Z_PK", "ZCHATSESSION", "ZISACTIVE", "ZCONTACTNAME"])
      try Self.requirePrimaryKey("ZWAGROUPMEMBER", in: db)
    }
    let quote = columns.contains("ZQUOTEDMESSAGE") ? "AND m.ZQUOTEDMESSAGE IS NULL" : ""
    eligibleMessage = """
      m.Z_PK > 0 AND m.ZMESSAGETYPE = 0 AND m.ZMEDIAITEM IS NULL
      AND m.ZPARENTMESSAGE IS NULL \(quote)
      AND m.ZMESSAGESTATUS IN (1,2,3,4,5,6,8)
      AND ((m.ZISFROMME = 0 AND m.ZFLAGS = 16777216) OR (m.ZISFROMME = 1 AND m.ZFLAGS = 16777280))
      AND typeof(m.ZSTANZAID) = 'text' AND length(CAST(m.ZSTANZAID AS BLOB)) BETWEEN 1 AND 256
      AND instr(m.ZSTANZAID, char(0)) = 0 AND trim(m.ZSTANZAID, char(9,10,11,12,13,32)) <> ''
      AND typeof(m.ZTEXT) = 'text'
      AND CASE WHEN length(CAST(m.ZTEXT AS BLOB)) > 65536 THEN 1
          ELSE instr(m.ZTEXT, char(0)) = 0 AND trim(m.ZTEXT, char(9,10,11,12,13,32)) <> '' END
      AND typeof(m.ZMESSAGEDATE) IN ('real','integer') AND m.ZMESSAGEDATE BETWEEN 250000000 AND 1500000000
      """
  }

  static func localKey(_ id: String) -> Int64? {
    let parts = id.split(separator: "-", maxSplits: 1)
    guard parts.count == 2, let key = Int64(parts[0]), key > 0 else { return nil }
    return key
  }

  private static func placeholders(_ count: Int) -> String {
    Array(repeating: "?", count: count).joined(separator: ",")
  }

  private func chatRows(_ selected: Set<String>?) throws -> [ReaderRow] {
    // Assistant reads only look up approved keys, even when discovery would overflow.
    if let selected {
      let keys = selected.compactMap(Self.localKey)
      guard !keys.isEmpty else { return [] }
      return try queryChats(
        scope: "c.Z_PK IN (\(Self.placeholders(keys.count)))", bindings: keys.map(ReaderValue.int))
    }

    // For the local picker, advance by the last SQL row before discarding unsafe labels.
    // Fail the whole refresh if more than 4,000 candidates survive the SQL filters.
    var rows = [ReaderRow]()
    var after: Int64 = 0
    for _ in 0..<16 {
      let batch = try queryChats(scope: "c.Z_PK > ?", bindings: [.int(after)])
      rows += batch
      if batch.count < 250 { return rows }
      guard let key = batch.last?.int("Z_PK"), key > after else { throw ReaderError.invalid }
      after = key
    }
    guard try queryChats(scope: "c.Z_PK > ?", bindings: [.int(after)], limit: 1).isEmpty
    else { throw ReaderError.tooLarge }
    return rows
  }

  private func queryChats(scope: String, bindings: [ReaderValue], limit: Int = 250) throws
    -> [ReaderRow]
  {
    try db.rows(
      """
      SELECT c.Z_PK, c.ZSESSIONTYPE, c.ZCONTACTJID, c.ZPARTNERNAME
      FROM ZWACHATSESSION c
      WHERE \(scope) AND c.ZREMOVED = 0 AND c.ZHIDDEN = 0
        AND ((c.ZSESSIONTYPE = 0 AND c.ZFLAGS = 272) OR (c.ZSESSIONTYPE = 1 AND c.ZFLAGS = 256))
        AND length(CAST(c.ZCONTACTJID AS BLOB)) BETWEEN 1 AND 256
        AND length(CAST(c.ZPARTNERNAME AS BLOB)) BETWEEN 1 AND 1024
        AND EXISTS (SELECT 1 FROM ZWAMESSAGE m WHERE m.ZCHATSESSION = c.Z_PK AND \(eligibleMessage))
      ORDER BY c.Z_PK LIMIT \(limit)
      """, bindings)
  }

  func chats(_ selected: Set<String>? = nil, deadline: ContinuousClock.Instant) throws
    -> [WhatsAppChat]
  {
    try chatRows(selected).compactMap { row in
      try Task.checkCancellation()
      guard ContinuousClock.now < deadline else { throw ReaderError.busy }
      guard let key = row.int("Z_PK"), let jid = row.string("ZCONTACTJID"),
        let name = row.string("ZPARTNERNAME"), let type = row.int("ZSESSIONTYPE")
      else { return nil }
      let group = type == 1
      guard
        group ? jid.hasSuffix("@g.us") : (jid.hasSuffix("@s.whatsapp.net") || jid.hasSuffix("@lid"))
      else { return nil }
      guard let title = WhatsAppReader.displayName(name) else { return nil }
      let digest = ReaderPrivacy.key("whatsapp", uuid, String(key), jid, String(type))
      return WhatsAppChat(key: key, id: "\(key)-\(digest)", title: title, group: group)
    }
  }

  func messages(
    chats: [Int64: WhatsAppChat], names: Bool, includeText: Bool, after: WhatsAppPosition? = nil,
    exact: Int64? = nil
  ) throws -> [ReaderRow] {
    guard !chats.isEmpty else { return [] }
    let includeMember = names && hasMembers && chats.values.contains { $0.group }
    let member = includeMember ? "g.ZCONTACTNAME" : "NULL"
    let join =
      includeMember
      ? """
      LEFT JOIN ZWAGROUPMEMBER g ON g.Z_PK = m.ZGROUPMEMBER
        AND m.ZISFROMME = 0 AND g.ZISACTIVE = 1 AND g.ZCHATSESSION = m.ZCHATSESSION
        AND length(CAST(g.ZCONTACTNAME AS BLOB)) BETWEEN 1 AND 1024
      """ : ""
    let projection =
      includeText
      ? "CASE WHEN typeof(m.ZTEXT) = 'text' AND length(CAST(m.ZTEXT AS BLOB)) <= 65536 THEN m.ZTEXT END"
      : "NULL"
    var bindings = chats.keys.sorted().map(ReaderValue.int)
    var condition = ""
    if let after {
      condition = "AND (m.ZMESSAGEDATE, m.Z_PK) < (?, ?)"
      bindings += [.real(after.date), .int(after.key)]
    } else if let exact {
      condition = "AND m.Z_PK = ?"
      bindings.append(.int(exact))
    }
    return try db.rows(
      """
      SELECT m.Z_PK, m.ZCHATSESSION, m.ZMESSAGEDATE, m.ZSTANZAID, m.ZISFROMME, \(projection) AS body, \(member) AS member
      FROM ZWAMESSAGE m \(join)
      WHERE m.ZCHATSESSION IN (\(Self.placeholders(chats.count))) \(condition) AND \(eligibleMessage)
      ORDER BY m.ZMESSAGEDATE DESC, m.Z_PK DESC LIMIT 250
      """, bindings)
  }
}
