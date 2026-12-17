import Foundation

struct CallHistoryPosition {
  let date: Double
  let row: Int64

  init(_ value: String) throws {
    let parts = value.split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count == 2, let time = Double(parts[0]), time.isFinite, time >= 0,
      let key = Int64(parts[1]), key > 0
    else { throw MCPErrorPayload.cursorInvalid() }
    date = time
    row = key
  }

  init(_ item: ReaderRow) throws {
    guard let time = item.double("ZDATE"), time.isFinite, let key = item.int("Z_PK"), key > 0
    else { throw ReaderError.invalid }
    date = time
    row = key
  }

  var value: String { "\(date):\(row)" }
}

/// Only fixed SQL fragments are interpolated. Service and direction selection
/// precede LIMIT, cursor advancement and contact lookup.
struct CallHistoryStore {
  private let db: ReadOnlyStore
  private let conditions: [String]
  private let messageColumn: String
  private let idIndexed: Bool

  init(_ url: URL, deadline: ContinuousClock.Instant) throws {
    let db = try ReadOnlyStore(url, deadline: min(deadline, .now.advanced(by: .milliseconds(200))))
    try db.require(
      "ZCALLRECORD",
      columns: [
        "Z_PK", "ZUNIQUE_ID", "ZDATE", "ZDURATION", "ZORIGINATED", "ZANSWERED", "ZCALLTYPE",
        "ZSERVICE_PROVIDER", "ZADDRESS", "ZCOMMUNICATIONTRUSTSCORE", "ZWASEMERGENCYCALL",
        "ZPARTICIPANTGROUPUUID", "ZNUMBER_AVAILABILITY",
      ])
    guard try db.hasIndex("ZCALLRECORD", prefix: ["ZDATE"]) else { throw ReaderError.unsupported }
    let primary = try db.rows(
      "SELECT name,type FROM pragma_table_info('ZCALLRECORD') WHERE pk>0 LIMIT 2")
    guard primary.count == 1, primary.first?.string("name") == "Z_PK",
      primary.first?.string("type")?.uppercased() == "INTEGER"
    else { throw ReaderError.unsupported }
    let columns = try db.columns("ZCALLRECORD")
    var conditions = [
      "Z_PK = rowid", "Z_PK > 0", "ZCOMMUNICATIONTRUSTSCORE IN (4,5,6,7,8,9)",
      "ZWASEMERGENCYCALL = 0", "ZNUMBER_AVAILABILITY = 0", "ZPARTICIPANTGROUPUUID IS NULL",
      "ZANSWERED IN (0,1)", "typeof(ZDATE) IN ('integer','real')", "ZDATE BETWEEN 0 AND ?",
      "typeof(ZDURATION) IN ('integer','real')", "ZDURATION BETWEEN 0 AND 604800",
      "typeof(ZUNIQUE_ID) = 'text'", "length(CAST(ZUNIQUE_ID AS BLOB)) = 36",
    ]
    let flags: Set<String> = [
      "ZDELETED", "ZISDELETED", "ZLOCKED", "ZISLOCKED", "ZISSENSITIVE", "ZISENCRYPTED",
      "ZISBLOCKED", "ZFILTERED_OUT_REASON", "ZISHIDDEN", "ZISPRIVATE",
    ]
    let absent: Set<String> = [
      "ZJUNKIDENTIFICATIONCATEGORY", "ZBLOCKEDBYEXTENSION", "ZBLOCKEDBYEXTENSIONNAME",
      "ZDATEDELETED", "ZDELETIONDATE",
    ]
    let sensitive = [
      "DELET", "LOCK", "SENSITIV", "ENCRYPT", "TRASH", "PRIVAT", "HIDDEN", "EXPIR", "RESTRICT",
      "SECUR", "FILTER",
      "REVOK", "PROTECT", "HIDE", "VISIB", "JUNK", "SPAM", "EMERGENCY", "REDACT", "TOMBSTONE",
    ]
    for column in columns where column != "ZWASEMERGENCYCALL" {
      if flags.contains(column) {
        conditions.append("\(column) = 0")
      } else if absent.contains(column) {
        conditions.append("\(column) IS NULL")
      } else if ["ZUSEDEMERGENCYVIDEOSTREAMING", "ZJUNKCONFIDENCE"].contains(column) {
        // These optional indicators have no default on Apple's 44–46 models.
        conditions.append("(\(column) IS NULL OR \(column) = 0)")
      } else if sensitive.contains(where: { column.contains($0) }) {
        throw ReaderError.unsupported
      }
    }
    conditions += try Self.linkedExclusions(
      db, modern: columns.contains("ZUSEDEMERGENCYVIDEOSTREAMING"))
    idIndexed = try !db.rows(
      """
      SELECT 1 FROM pragma_index_list('ZCALLRECORD') AS idx
      JOIN pragma_index_xinfo(idx.name) AS part ON part.seqno = 0
      WHERE idx.partial = 0 AND part.name = 'ZUNIQUE_ID' AND part.coll = 'BINARY'
      LIMIT 1
      """
    ).isEmpty
    self.db = db
    self.conditions = conditions
    messageColumn = columns.contains("ZHASMESSAGE") ? "ZHASMESSAGE" : "0"
  }

  func rows(_ request: MCPScopedReadRequest, row: Int64? = nil, limit: Int) throws -> [ReaderRow] {
    let selection = request.selection
    var predicate = conditions
    var values = [ReaderValue.real(Date.timeIntervalSinceReferenceDate + 60)]
    var services = [String]()
    if selection.resourceIDs.contains("phone") {
      services.append("(ZSERVICE_PROVIDER IN (?,?) AND ZCALLTYPE = 1)")
      values += [.text("com.apple.Telephony"), .text("com.apple.coretelephony")]
    }
    if selection.resourceIDs.contains("facetime") {
      services.append("(ZSERVICE_PROVIDER IN (?,?) AND ZCALLTYPE IN (8,16))")
      values += [
        .text("com.apple.FaceTime"),
        .text("com.apple.telephonyutilities.callservicesd.facetimeprovider"),
      ]
    }
    guard !services.isEmpty else { throw MCPErrorPayload.sourceDenied() }
    predicate.append("(" + services.joined(separator: " OR ") + ")")
    predicate.append("ZORIGINATED IN (?,?)")
    values += [
      selection.fields.contains("incoming") ? .int(0) : .null,
      selection.fields.contains("outgoing") ? .int(1) : .null,
    ]
    if let row {
      predicate.append("rowid = ?")
      values.append(.int(row))
    } else if let cursor = request.cursor {
      let position = try CallHistoryPosition(cursor)
      predicate.append("(ZDATE, rowid) < (?,?)")
      values += [.real(position.date), .int(position.row)]
    }
    values.append(.int(Int64(limit)))
    let messages =
      selection.canReadContent && selection.fields.contains("voicemail") ? messageColumn : "0"
    return try db.rows(
      """
      SELECT Z_PK, ZUNIQUE_ID, ZDATE, ZDURATION, ZORIGINATED, ZANSWERED, ZCALLTYPE,
        CASE WHEN typeof(ZADDRESS) = 'text' AND length(CAST(ZADDRESS AS BLOB)) <= 254
          AND instr(ZADDRESS,char(0)) = 0 AND ZADDRESS NOT GLOB '*[^ -~]*' THEN ZADDRESS END AS handle,
        \(messages) AS has_message
      FROM ZCALLRECORD WHERE \(predicate.joined(separator: " AND "))
      ORDER BY ZDATE DESC, rowid DESC LIMIT ?
      """, values, limit: limit)
  }

  private static func linkedExclusions(_ db: ReadOnlyStore, modern: Bool) throws -> [String] {
    let tables = try db.rows(
      """
      SELECT name FROM sqlite_master WHERE type IN ('table','view')
        AND (name LIKE '%EMERGENCYMEDIA%' OR name LIKE '%REMOTEPARTICIPANTHANDLES%')
      """)
    if tables.isEmpty, !modern { return [] }
    let media = "ZEMERGENCYMEDIAITEM"
    let handles = "Z_2REMOTEPARTICIPANTHANDLES"
    let calls = "Z_2REMOTEPARTICIPANTCALLS"
    guard Set(tables.compactMap { $0.string("name") }) == [media, handles] else {
      throw ReaderError.unsupported
    }
    try db.require(media, columns: ["ZUPLOADEDFORCALL"])
    try db.require(handles, columns: [calls, "Z_4REMOTEPARTICIPANTHANDLES"])
    guard try db.hasIndex(media, prefix: ["ZUPLOADEDFORCALL"]),
      try db.hasIndex(handles, prefix: [calls])
    else { throw ReaderError.unsupported }
    return [
      "NOT EXISTS (SELECT 1 FROM \(media) WHERE ZUPLOADEDFORCALL=ZCALLRECORD.Z_PK)",
      "NOT EXISTS (SELECT 1 FROM \(handles) WHERE \(calls)=ZCALLRECORD.Z_PK LIMIT 1 OFFSET 1)",
    ]
  }

  /// A binary unique index still allows two spellings of the same UUID.
  /// Read only matching prefix ranges, never the entire call log. The first
  /// three hex letters have at most eight case variants. Digits are unchanged.
  private func prefixes(_ uuid: String) -> [String] {
    var ranges = [""]
    for character in uuid {
      if character.isLetter {
        if ranges.count == 8 { break }
        ranges = ranges.flatMap { [$0 + character.uppercased(), $0 + character.lowercased()] }
      } else {
        for index in ranges.indices { ranges[index].append(character) }
      }
    }
    return ranges
  }

  func unambiguous(_ candidates: [String]) throws -> [String] {
    guard idIndexed, !candidates.isEmpty, candidates.count <= 25 else { return [] }
    let ranges = Set(candidates.flatMap(prefixes))
    let bounds = Array(repeating: "(?)", count: ranges.count).joined(separator: ",")
    let ids = Array(repeating: "?", count: candidates.count).joined(separator: ",")
    // The prefixes are disjoint. '~' sorts above every UUID character in
    // binary order. Count excluded calls too and never use a partial result.
    return try db.rows(
      """
      WITH bounds(lo) AS (VALUES \(bounds)), possible AS MATERIALIZED (
        SELECT ZUNIQUE_ID AS uuid FROM bounds CROSS JOIN ZCALLRECORD
        WHERE ZUNIQUE_ID COLLATE BINARY >= lo AND ZUNIQUE_ID COLLATE BINARY < (lo || '~')
          AND typeof(ZUNIQUE_ID) = 'text' AND length(CAST(ZUNIQUE_ID AS BLOB)) = 36
        LIMIT 8193
      )
      SELECT upper(uuid) AS matched FROM possible
      WHERE (SELECT count(*) FROM possible) <= 8192 AND uuid COLLATE NOCASE IN (\(ids))
      GROUP BY uuid COLLATE NOCASE HAVING count(*) = 1
      """, ranges.map(ReaderValue.text) + candidates.map(ReaderValue.text)
    ).compactMap { $0.string("matched") }
  }
}
