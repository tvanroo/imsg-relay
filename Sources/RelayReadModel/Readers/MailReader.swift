import Foundation

#if os(macOS)
  import Darwin
#endif

/// Only the V10 layout has a known date epoch and message path. Never fall back to a
/// stale store from an older macOS installation when Mail's current index is absent.
struct MailReader: SQLiteAccessProbing {
  private let root: URL
  private var index: URL { root.appendingPathComponent("MailData/Envelope Index") }

  init(
    root: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
      "Library/Mail/V10")
  ) {
    self.root = root
  }

  func probeAccess(for selection: MCPResourceSelection?) async throws -> TCCAuthorizationStatus {
    let status = ReaderPrivacy.status([index])
    guard status == .authorized else { return status }
    if let selection, selection.resourceIDs.count > MCPResourceSelection.maximumSelectedResources {
      return .restricted
    }
    let available = try EnvelopeIndex(index, selected: selection?.resourceIDs).mailboxes
    guard let selection else { return .authorized }
    return available.contains(where: { selection.resourceIDs.contains($0.id) })
      ? .authorized : .restricted
  }

  func resources() async throws -> [MCPReaderResource] {
    let snapshot = try ReaderPrivacy.snapshot([index])
    let choices = try EnvelopeIndex(index).mailboxes.map {
      MCPReaderResource(id: $0.id, title: $0.displayTitle)
    }
    guard try ReaderPrivacy.snapshot([index]) == snapshot else { throw ReaderError.busy }
    return choices
  }

  func page(_ request: MCPScopedReadRequest) async throws -> MCPScopedPage {
    try request.checkDeadline()
    guard request.source == .mail, !request.selection.resourceIDs.isEmpty else {
      throw MCPErrorPayload.sourceDenied()
    }
    guard request.selection.resourceIDs.count <= MCPResourceSelection.maximumSelectedResources
    else { throw ReaderError.tooLarge }
    let snapshot = try ReaderPrivacy.snapshot([index])
    if request.cursor != nil || request.snapshot != nil {
      guard request.snapshot == snapshot else { throw MCPErrorPayload.cursorInvalid() }
    }
    let store = try EnvelopeIndex(
      index, selected: request.selection.resourceIDs, deadline: request.deadline)
    let boxes = store.mailboxes.filter { request.selection.resourceIDs.contains($0.id) }
    guard !boxes.isEmpty else { throw MCPErrorPayload.sourceDenied() }
    let rows = try store.messages(in: boxes, cursor: request.cursor)
    var records = [NormalizedSourceRecord]()
    var nextCursor: String?
    for (offset, row) in rows.enumerated() {
      try request.checkDeadline()
      guard let position = MailPosition(row) else { throw ReaderError.unsupported }
      // Metadata only, even for callers allowed to open individual messages.
      if let envelope = MailEnvelope(row, in: boxes, position: position) {
        let record = envelope.record(body: nil)
        if request.query.map({ record.matchesLiteralQuery($0) }) ?? true {
          records.append(record)
        }
      }
      if records.count >= max(1, min(request.limit, 25)) || offset == 249 {
        if offset + 1 < rows.count || rows.count == 250 { nextCursor = position.cursor }
        break
      }
    }
    try request.checkDeadline()
    guard try ReaderPrivacy.snapshot([index]) == snapshot else {
      throw MCPErrorPayload.cursorInvalid()
    }
    MCPReadBudget.checks?.requireSnapshot([index], matching: snapshot)
    return MCPScopedPage(records: records, nextCursor: nextCursor, snapshot: snapshot)
  }

  func read(rawRecordKey: String, request: MCPScopedReadRequest) async throws
    -> NormalizedSourceRecord?
  {
    try request.checkDeadline()
    let key = rawRecordKey.split(separator: ":")
    guard request.source == .mail, request.selection.canReadContent, key.count == 3,
      request.selection.resourceIDs.count <= MCPResourceSelection.maximumSelectedResources,
      request.selection.resourceIDs.contains(String(key[0])), let id = Int64(key[1]), id > 0
    else { return nil }

    let snapshot = try ReaderPrivacy.snapshot([index])
    let store = try EnvelopeIndex(index, selected: [String(key[0])], deadline: request.deadline)
    guard let box = store.mailboxes.first(where: { $0.id == key[0] }),
      let row = try store.messages(in: [box], rowID: id).first,
      let position = MailPosition(row),
      let envelope = MailEnvelope(row, in: [box], position: position), envelope.key == rawRecordKey
    else { return nil }

    try request.checkDeadline()
    var body: String?
    if let file = box.messageFile(id, under: root),
      let version = try? ReaderPrivacy.fileVersion(file),
      let bytes = try? ReaderPrivacy.data(file, maxBytes: 2 * 1024 * 1024)
    {
      do {
        body = try MailMIME.extract(
          bytes, messageID: envelope.messageID, sender: envelope.sender, deadline: request.deadline)
        if body != nil {
          guard (try? ReaderPrivacy.fileVersion(file)) == version else { return nil }
          MCPReadBudget.checks?.requireInput {
            guard try ReaderPrivacy.fileVersion(file) == version else { throw ReaderError.busy }
          }
        }
      } catch MailMIME.Failure.protectedMessage {
        return nil
      } catch MailMIME.Failure.malformed {
        body = nil
      }
    }
    try request.checkDeadline()
    // Covers moves, deletions and index replacements while decoding outside SQLite.
    guard try ReaderPrivacy.snapshot([index]) == snapshot else { return nil }
    MCPReadBudget.checks?.requireSnapshot([index], matching: snapshot)
    return envelope.record(body: body)
  }
}

private struct EnvelopeIndex {
  let db: ReadOnlyStore
  let mailboxes: [MailBox]
  let filters: [String]

  init(
    _ index: URL, selected: Set<String>? = nil,
    deadline: ContinuousClock.Instant = .now.advanced(by: .milliseconds(200))
  )
    throws
  {
    db = try ReadOnlyStore(index, deadline: deadline)
    try db.require(
      "messages",
      columns: [
        "mailbox", "deleted", "flags", "date_received", "sender", "subject", "global_message_id",
      ])
    try db.require("subjects", columns: ["subject"])
    try db.require("addresses", columns: ["address"])
    try db.require("message_global_data", columns: ["message_id_header"])
    try db.require("mailboxes", columns: ["url"])
    let columns = try db.columns("messages")
    // Apple Mail V10 flags 1 << 1 (deleted) and 1 << 3 (encrypted).
    var eligibility = ["typeof(m.flags) = 'integer'", "m.flags >= 0", "(m.flags & 10) = 0"]
    for (alias, table) in [
      ("m", "messages"), ("s", "subjects"), ("a", "addresses"), ("g", "message_global_data"),
    ] {
      eligibility += try Self.safetyPredicates(db, table: table, alias: alias)
    }
    if columns.contains("ORIGINAL_MAILBOX") {
      eligibility.append("(m.original_mailbox IS NULL OR m.original_mailbox IN (0, m.mailbox))")
    }
    filters = eligibility
    var indexed = false
    for prefix in [
      ["mailbox", "date_received"], ["mailbox", "deleted", "date_received"],
      ["mailbox", "visible", "date_received"],
    ] {
      if try db.hasIndex("messages", prefix: prefix) {
        indexed = true
        break
      }
    }
    guard indexed else { throw ReaderError.unsupported }
    let allowed = try Self.safetyPredicates(db, table: "mailboxes", alias: "b")
    let condition = allowed.isEmpty ? "1" : allowed.joined(separator: " AND ")
    mailboxes = try Self.catalog(db, condition: condition, selected: selected)
  }

  // Stay in the same read transaction and time budget across windows. Advance by
  // the last database row, including when every URL in a window was ineligible.
  private static func catalog(_ db: ReadOnlyStore, condition: String, selected: Set<String>?) throws
    -> [MailBox]
  {
    var boxes = [MailBox]()
    var after: Int64 = 0
    for window in 0...16 {
      let rows = try db.rows(
        """
        SELECT b.ROWID AS boxID, b.url FROM mailboxes b
        WHERE b.ROWID > ? AND \(condition) AND length(CAST(b.url AS BLOB)) BETWEEN 1 AND 2048
        ORDER BY b.ROWID LIMIT \(window == 16 ? 1 : 250)
        """, [.int(after)])
      guard !rows.isEmpty else { break }
      guard window < 16 else { throw ReaderError.tooLarge }
      guard let last = rows.last?.int("boxID"), last > after else { throw ReaderError.unsupported }
      for row in rows {
        guard let box = MailBox(row), selected?.contains(box.id) ?? true else { continue }
        boxes.append(box)
        // An existing grant can still use its approved mailboxes in a larger library.
        if boxes.count == selected?.count { return boxes }
      }
      if rows.count < 250 { break }
      after = last
    }
    return boxes
  }

  /// A new protection column invalidates the known layout until its semantics are verified.
  /// Never turn an unknown privacy state, including NULL, into permission.
  private static func safetyPredicates(_ db: ReadOnlyStore, table: String, alias: String) throws
    -> [String]
  {
    let markers = [
      "DELET", "HIDDEN", "HIDE", "VISIB", "CRYPT", "LOCK", "TRASH", "EXPIR",
      "PROTECT", "PRIVATE", "SENSITIVE", "RESTRICT", "SECUR", "REDACT",
    ]
    let denied = [
      "DELETED", "HIDDEN", "ENCRYPTED", "LOCKED", "TRASHED", "EXPIRED", "PROTECTED", "PRIVATE",
      "RESTRICTED",
    ]
    var checks = [String]()
    for name in try db.columns(table).sorted() where markers.contains(where: { name.contains($0) })
    {
      if table == "mailboxes" && name == "DELETED_COUNT" { continue }
      let flag = name.hasPrefix("IS_") ? String(name.dropFirst(3)) : name
      guard flag == "VISIBLE" || denied.contains(flag) else { throw ReaderError.unsupported }
      checks.append("\(alias).\(name) = \(flag == "VISIBLE" ? 1 : 0)")
    }
    return checks
  }

  func messages(in boxes: [MailBox], cursor: String? = nil, rowID: Int64? = nil) throws
    -> [ReaderRow]
  {
    guard !boxes.isEmpty else { return [] }
    var bindings = [ReaderValue]()
    var conditions = filters
    if let rowID {
      conditions.append("m.ROWID = ?")
      bindings.append(.int(rowID))
    }
    if let cursor {
      let fields = cursor.split(separator: ":")
      guard fields.count == 2, let time = Double(fields[0]), time.isFinite,
        let id = Int64(fields[1]), id > 0
      else { throw MCPErrorPayload.cursorInvalid() }
      conditions.append("(m.date_received, m.ROWID) < (?, ?)")
      bindings += [.real(time), .int(id)]
    }
    // IN (...) can force a temporary sort of every selected mailbox. Use one
    // ordered index seek per mailbox, merged under a single candidate limit.
    let seeks = boxes.map { _ in "SELECT * FROM eligible WHERE boxID = ?" }.joined(
      separator: " UNION ALL ")
    bindings += boxes.map { .int($0.rowID) }
    return try db.rows(
      """
      WITH eligible AS NOT MATERIALIZED (
        SELECT m.ROWID AS messageRow, m.date_received AS received, m.mailbox AS boxID,
          s.subject AS subject, a.address AS address, g.message_id_header AS headerID
        FROM messages m
        JOIN subjects s ON s.ROWID = m.subject
        JOIN addresses a ON a.ROWID = m.sender
        JOIN message_global_data g ON g.ROWID = m.global_message_id
        WHERE \(conditions.joined(separator: " AND "))
      )
      \(seeks)
      ORDER BY received DESC, messageRow DESC
      LIMIT 250
      """, bindings)
  }
}

private struct MailPosition {
  let time: Double
  let id: Int64
  var cursor: String { "\(time):\(id)" }

  init?(_ row: ReaderRow) {
    guard let received = row.double("received"), received.isFinite, received > 0,
      received < 253_402_300_800, let rowID = row.int("messageRow"), rowID > 0
    else { return nil }
    time = received
    id = rowID
  }
}

private struct MailEnvelope {
  let key: String
  let box: MailBox
  let messageID: String
  let subject: String
  let sender: String
  let date: Date

  init?(_ row: ReaderRow, in boxes: [MailBox], position: MailPosition) {
    guard let box = boxes.first(where: { $0.rowID == row.int("boxID") }),
      let header = row.string("headerID"), !header.isEmpty, header.utf8.count <= 998,
      let title = row.string("subject"), title.utf8.count <= 8192,
      let address = row.string("address"), address.utf8.count <= 320
    else { return nil }
    self.box = box
    messageID = header
    sender = ReaderPrivacy.clean(address)
    subject = ReaderPrivacy.clean(title)
    guard !sender.isEmpty, !subject.isEmpty else { return nil }
    date = Date(timeIntervalSince1970: position.time)
    key = "\(box.id):\(position.id):" + ReaderPrivacy.key(header, address, title, position.cursor)
  }

  func record(body: String?) -> NormalizedSourceRecord {
    let text = body.map { truncateUTF8OrChars($0, maxCharacters: 24576, maxUTF8Bytes: 24576) }
    return NormalizedSourceRecord(
      source: .mail, rawRecordKey: key, timestamp: date,
      title: subject, snippet: "\(sender) · \(box.label)", hasPreview: false,
      searchableFields: [sender, box.label],
      payload: .mail(
        from: sender, mailbox: box.label, bodyText: text?.text, bodyAvailable: body != nil),
      resourceID: box.id, truncated: text?.truncated ?? false)
  }
}

private struct MailBox {
  let rowID: Int64
  let id: String
  let label: String
  let displayTitle: String
  let account: String
  let folders: [String]

  init?(_ row: ReaderRow) {
    guard let rowID = row.int("boxID"), rowID > 0,
      let url = row.string("url"), url.utf8.count <= 2048,
      let parts = URLComponents(string: url),
      let scheme = parts.scheme?.lowercased(), ["imap", "imaps", "local", "ews"].contains(scheme),
      parts.user == nil, parts.password == nil, parts.port == nil, parts.query == nil,
      parts.fragment == nil,
      let account = parts.host, UUID(uuidString: account) != nil
    else { return nil }
    let encoded = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
    guard (2...13).contains(encoded.count), encoded.first == "" else { return nil }
    var folders = [String]()
    for component in encoded.dropFirst() {
      guard let name = component.removingPercentEncoding, !name.isEmpty, !name.hasPrefix("."),
        !name.contains("/"), !name.contains("\\"), !name.contains(":"),
        !["trash", "deleted items", "deleted messages"].contains(name.lowercased()),
        ReaderPrivacy.clean(name) == name
      else { return nil }
      folders.append(name)
    }
    guard let label = folders.last else { return nil }
    self.rowID = rowID
    id = ReaderPrivacy.key("mail", String(rowID), url)
    self.label = label
    self.account = account
    self.folders = folders
    displayTitle = "\(folders.joined(separator: " › ")) · \(account.prefix(8))"
  }

  func messageFile(_ rowID: Int64, under root: URL) -> URL? {
    var box = root.appendingPathComponent(account)
    for name in folders { box.appendPathComponent(name + ".mbox") }
    #if os(macOS)
      let fd = open(box.path, O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC | O_RDONLY | O_NONBLOCK)
      guard fd >= 0 else { return nil }
      guard let directory = fdopendir(fd) else {
        close(fd)
        return nil
      }
      defer { closedir(directory) }
      // Mail partitions rows in groups of 1,000. For example, 12345 is in Data/2/1/.
      let shards = String(rowID).dropLast(3).reversed()
      var candidates = 0
      var match: URL?
      for offset in 0...32 {
        errno = 0
        guard let child = readdir(directory) else {
          guard errno == 0 else { return nil }
          break
        }
        guard offset < 32 else { return nil }
        let entry = child.pointee
        let name = withUnsafeBytes(of: entry.d_name) {
          String(decoding: $0.prefix(Int(entry.d_namlen)), as: UTF8.self)
        }
        guard UUID(uuidString: name) != nil else { continue }
        candidates += 1
        guard candidates <= 4 else { return nil }
        var data = box.appendingPathComponent(name).appendingPathComponent("Data")
        for digit in shards { data.appendPathComponent(String(digit)) }
        let file = data.appendingPathComponent("Messages/\(rowID).emlx")
        do {
          _ = try ReaderPrivacy.regularFile(file)
          guard match == nil else { return nil }
          match = file
        } catch ReaderError.unavailable {
          continue
        } catch {
          return nil
        }
      }
      return match
    #else
      return nil
    #endif
  }
}
