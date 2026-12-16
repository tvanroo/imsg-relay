import Foundation

extension SafariStore {
  // Only the saved visit database and the iCloud tab database participate.
  // In particular, never query session recovery or recently closed tabs.
  func database(deadline: ContinuousClock.Instant) throws -> ReadOnlyStore {
    let db = try ReadOnlyStore(url, deadline: min(deadline, .now.advanced(by: .milliseconds(200))))
    guard db.userVersion == 0 else { throw ReaderError.unsupported }
    if kind == .history {
      try db.require(
        "history_visits",
        columns: [
          "id", "history_item", "visit_time", "title", "load_successful",
          "synthesized", "http_non_get", "redirect_destination",
        ])
      try db.require("history_items", columns: ["id", "url", "visit_count"])
      guard
        try db.hasIndex("history_visits", prefix: ["visit_time"])
          || db.hasIndex("history_visits", prefix: ["history_item", "visit_time"])
      else { throw ReaderError.unsupported }
      for table in ["history_visits", "history_items"] {
        guard
          try db.rows(
            "SELECT name FROM pragma_table_info(?) WHERE pk = 1 AND upper(type) = 'INTEGER'",
            [.text(table)]
          )
          .first?.string("name")?.lowercased() == "id"
        else { throw ReaderError.unsupported }
      }
      _ = try visibility(db, table: "history_visits", alias: "v")
      _ = try visibility(db, table: "history_items", alias: "i")
    } else {
      guard kind == .tabs else { throw ReaderError.unsupported }
      try db.require(
        "cloud_tabs",
        columns: ["device_uuid", "tab_uuid", "title", "url", "is_pinned", "is_showing_reader"])
      try db.require("cloud_tab_devices", columns: ["device_uuid"])
      guard try db.hasIndex("cloud_tab_devices", prefix: ["device_uuid"]) else {
        throw ReaderError.unsupported
      }
      _ = try visibility(db, table: "cloud_tabs", alias: "t")
      _ = try visibility(db, table: "cloud_tab_devices", alias: "d")
    }
    return db
  }

  private func visibility(_ db: ReadOnlyStore, table: String, alias: String) throws -> String {
    let columns = try db.columns(table)
    let flags: Set<String> = [
      "IS_PRIVATE", "PRIVATE", "IS_DELETED", "DELETED", "IS_HIDDEN",
      "IS_LOCKED", "IS_ENCRYPTED", "IS_CLOSED", "IS_EXPIRED", "IS_TRASHED", "ATTRIBUTES",
    ]
    // Generated or hidden columns can be omitted from table_info.
    guard
      try db.rows("SELECT hidden FROM pragma_table_xinfo(?) WHERE hidden != 0", [.text(table)])
        .isEmpty
    else {
      throw ReaderError.unsupported
    }
    let sensitive = [
      "PRIV", "DELET", "HIDDEN", "LOCK", "ENCRYPT", "CLOSED", "EXPIR", "TRASH", "TOMBSTONE",
      "RESTRICT", "FLAG", "SENSITIVE", "DISABLE", "VISIBILITY",
    ]
    guard
      !columns.subtracting(flags).contains(where: { name in
        sensitive.contains(where: { name.contains($0) })
      })
    else { throw ReaderError.unsupported }
    return flags.intersection(columns).sorted().map { " AND \(alias).\"\($0)\" = 0" }.joined()
  }

  func fetch(after: SafariPosition?, exact: Int64?, limit: Int, deadline: ContinuousClock.Instant)
    throws -> [SafariItem]
  {
    let db = try database(deadline: deadline)
    var sql: String
    let timestampOrder: Bool
    if kind == .history {
      // Some Safari versions only index (history_item, visit_time). In those
      // layouts seek by insertion order instead of sorting the whole database.
      timestampOrder = try db.hasIndex("history_visits", prefix: ["visit_time"])
      sql = """
        SELECT v.rowid AS rid, v.visit_time AS stamp, v.title, i.url, i.id AS identity
        FROM history_visits v CROSS JOIN history_items i
        WHERE i.rowid = v.history_item AND i.id = i.rowid AND v.id = v.rowid
          AND v.load_successful = 1 AND v.http_non_get = 0 AND v.synthesized = 0
          AND v.redirect_destination IS NULL AND i.visit_count > 0
          AND v.visit_time BETWEEN 0 AND ?
          AND length(CAST(i.url AS BLOB)) <= 8192 AND length(CAST(coalesce(v.title,'') AS BLOB)) <= 4096
        """
      sql += try visibility(db, table: "history_visits", alias: "v")
      sql += try visibility(db, table: "history_items", alias: "i")
    } else {
      timestampOrder = false
      let deviceCheck = try visibility(db, table: "cloud_tab_devices", alias: "d")
      sql = """
        SELECT t.rowid AS rid, NULL AS stamp, t.title, t.url, t.tab_uuid AS identity
        FROM cloud_tabs t
        WHERE t.tab_uuid != '' AND t.device_uuid != ''
          AND length(CAST(t.url AS BLOB)) <= 8192 AND length(CAST(coalesce(t.title,'') AS BLOB)) <= 4096
          AND (SELECT count(*) FROM cloud_tab_devices d WHERE d.device_uuid = t.device_uuid \(deviceCheck)) = 1
        """
      sql += try visibility(db, table: "cloud_tabs", alias: "t")
    }
    var values: [ReaderValue] =
      kind == .history ? [.real(Date().timeIntervalSinceReferenceDate + 86400)] : []
    let row = kind == .history ? "v.rowid" : "t.rowid"
    if let exact {
      sql += " AND \(row) = ?"
      values.append(.int(exact))
    } else if let after {
      if timestampOrder {
        guard let stamp = after.time else { throw MCPErrorPayload.cursorInvalid() }
        sql += " AND (v.visit_time, v.rowid) < (?, ?)"
        values.append(.real(stamp))
      } else {
        sql += " AND \(row) < ?"
      }
      values.append(.int(after.row))
    }
    sql +=
      timestampOrder
      ? " ORDER BY v.visit_time DESC, v.rowid DESC LIMIT ?" : " ORDER BY \(row) DESC LIMIT ?"
    values.append(.int(Int64(limit)))
    return try db.rows(sql, values, limit: limit).map { row in
      guard let id = row.int("rid"), id > 0 else { throw ReaderError.invalid }
      let stamp = row.double("stamp")
      guard kind != .history || stamp?.isFinite == true else { throw ReaderError.invalid }
      let identity = row.string("identity") ?? row.int("identity").map { String($0) } ?? ""
      return SafariItem(
        row: id, date: stamp.map(Date.init(timeIntervalSinceReferenceDate:)),
        identity: identity, title: row.string("title"), url: row.string("url"))
    }
  }
}
