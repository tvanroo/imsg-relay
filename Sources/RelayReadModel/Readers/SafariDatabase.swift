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
        let keys = try db.rows(
          "SELECT name, upper(type) AS type FROM pragma_table_info(?) WHERE pk > 0 LIMIT 2",
          [.text(table)])
        guard keys.count == 1, keys.first?.string("name")?.lowercased() == "id",
          keys.first?.string("type") == "INTEGER"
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
      // Bound the ambiguity check before grouping. Count hidden rows too.
      for table in ["cloud_tabs", "cloud_tab_devices"] {
        guard try db.rows("SELECT 1 FROM \(table) LIMIT 1 OFFSET 8192").isEmpty else {
          throw ReaderError.tooLarge
        }
        let keys = table == "cloud_tabs" ? ["device_uuid", "tab_uuid"] : ["device_uuid"]
        for key in keys {
          guard
            try db.rows("SELECT 1 FROM \(table) WHERE length(CAST(\(key) AS BLOB)) > 128 LIMIT 1")
              .isEmpty
          else { throw ReaderError.tooLarge }
        }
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
      "RESTRICT", "FLAG", "SENSITIV", "PROTECT", "SECURE", "REDACT", "HIDE", "DISABLE",
      "VISIBILITY",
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
          AND v.id > 0 AND i.id > 0 AND typeof(v.visit_time) IN ('real','integer')
          AND typeof(i.visit_count) = 'integer' AND typeof(i.url) = 'text'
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
        WITH unique_tabs AS (
          SELECT min(rowid) AS rid FROM cloud_tabs
          GROUP BY device_uuid COLLATE NOCASE, tab_uuid COLLATE NOCASE HAVING count(*) = 1
        ), unique_devices AS (
          SELECT device_uuid FROM cloud_tab_devices
          GROUP BY device_uuid COLLATE NOCASE HAVING count(*) = 1
        )
        SELECT t.rowid AS rid, NULL AS stamp, t.title, t.url, t.tab_uuid AS identity, t.device_uuid AS owner
        FROM unique_tabs u JOIN cloud_tabs t ON t.rowid = u.rid
        JOIN unique_devices ud ON ud.device_uuid COLLATE BINARY = t.device_uuid
        JOIN cloud_tab_devices d ON d.device_uuid COLLATE BINARY = t.device_uuid
        WHERE t.rowid > 0 AND typeof(t.device_uuid) = 'text' AND typeof(t.tab_uuid) = 'text'
          AND trim(t.device_uuid) != '' AND trim(t.tab_uuid) != ''
          AND instr(t.device_uuid, char(0)) = 0 AND instr(t.tab_uuid, char(0)) = 0
          AND typeof(t.url) = 'text'
          AND length(CAST(t.url AS BLOB)) <= 8192 AND length(CAST(coalesce(t.title,'') AS BLOB)) <= 4096
          \(deviceCheck)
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
      let identity: String
      if kind == .tabs {
        guard let owner = row.string("owner"), let tab = row.string("identity") else {
          throw ReaderError.invalid
        }
        identity = ReaderPrivacy.key(owner, tab)
      } else {
        guard let item = row.int("identity") else { throw ReaderError.invalid }
        identity = String(item)
      }
      return SafariItem(
        row: id, date: stamp.map(Date.init(timeIntervalSinceReferenceDate:)),
        identity: identity, title: row.string("title"), url: row.string("url"))
    }
  }
}
