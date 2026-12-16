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
      "ZBLOCKEDBYEXTENSION", "ZBLOCKEDBYEXTENSIONNAME", "ZDATEDELETED", "ZDELETIONDATE",
    ]
    let sensitive = [
      "DELET", "LOCK", "SENSITIVE", "ENCRYPT", "TRASH", "PRIVAT", "HIDDEN", "EXPIRE", "RESTRICT",
      "REVOK", "PROTECTED",
    ]
    for column in columns {
      if flags.contains(column) {
        conditions.append("\(column) = 0")
      } else if absent.contains(column) {
        conditions.append("\(column) IS NULL")
      } else if sensitive.contains(where: { column.contains($0) }) {
        throw ReaderError.unsupported
      }
    }
    idIndexed = try db.hasIndex("ZCALLRECORD", prefix: ["ZUNIQUE_ID"])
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
        CASE WHEN length(CAST(ZADDRESS AS BLOB)) <= 254 THEN CAST(ZADDRESS AS TEXT) END AS handle,
        \(messages) AS has_message
      FROM ZCALLRECORD WHERE \(predicate.joined(separator: " AND "))
      ORDER BY ZDATE DESC, rowid DESC LIMIT ?
      """, values, limit: limit)
  }

  /// A caller address and time are never a substitute for a unique call ID.
  func unambiguous(_ uuid: String) throws -> Bool {
    guard idIndexed else { return false }
    return try db.rows(
      "SELECT Z_PK FROM ZCALLRECORD WHERE ZUNIQUE_ID IN (?,?) LIMIT 2",
      [.text(uuid), .text(uuid.lowercased())], limit: 2
    ).count == 1
  }
}
