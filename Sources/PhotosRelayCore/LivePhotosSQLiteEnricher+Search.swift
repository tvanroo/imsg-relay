import Foundation
import RelayCore
import SQLite

#if canImport(SQLite3)
  import SQLite3
#else
  import SQLiteSwiftCSQLite
#endif

extension LivePhotosSQLiteEnricher {
  public func searchMatchingUUIDs(query: String, limit: Int) async -> [String] {
    guard !databasePath.isEmpty, !Task.isCancelled, limit > 0, query.utf8.count <= 512,
      !query.contains("\0")
    else {
      return []
    }
    let terms = query.lowercased().split(whereSeparator: { $0.isWhitespace })
      .filter { $0.count >= 2 }.map(String.init)
    guard !terms.isEmpty, terms.count <= 8 else { return [] }

    // LIMIT bounds results, not the cost of a substring scan on the private Photos schema.
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(500))
    let candidates =
      (try? Self.withSearchDB(Self.psiPath(databasePath), deadline: deadline) { db in
        try Self.indexMatches(db, terms: terms)
      }) ?? []
    return
      (try? Self.withSearchDB(databasePath, deadline: deadline) { db in
        try Self.visibleMatches(db, candidates: candidates, term: terms[0], limit: min(limit, 200))
      }) ?? []
  }

  private static func psiPath(_ path: String) -> String {
    URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent(
      "search/psi.sqlite"
    ).path
  }

  private final class SearchBudget {
    let end: ContinuousClock.Instant?
    init(_ end: ContinuousClock.Instant?) { self.end = end }
    var expired: Bool { Task.isCancelled || (end.map { ContinuousClock.now >= $0 } ?? false) }
  }

  private static func withSearchDB<T>(
    _ path: String, deadline: ContinuousClock.Instant?, read: (Connection) throws -> T
  ) throws -> T {
    let budget = SearchBudget(deadline)
    guard !budget.expired, !path.isEmpty, FileManager.default.fileExists(atPath: path)
    else { throw CancellationError() }
    let db = try Connection(path, readonly: true)
    db.busyTimeout = deadline == nil ? 2 : 0.025
    if deadline != nil { sqlite3_limit(db.handle, SQLITE_LIMIT_LENGTH, 2 * 1024 * 1024) }
    let context = Unmanaged.passRetained(budget)
    sqlite3_progress_handler(
      db.handle, 1000,
      { raw in
        guard let raw else { return 1 }
        return Unmanaged<SearchBudget>.fromOpaque(raw).takeUnretainedValue().expired ? 1 : 0
      }, context.toOpaque())
    defer {
      sqlite3_progress_handler(db.handle, 0, nil, nil)
      context.release()
    }
    try db.execute("PRAGMA query_only=ON; PRAGMA trusted_schema=OFF; BEGIN")
    let value = try read(db)
    guard !budget.expired else { throw CancellationError() }
    return value
  }

  private struct PSI {
    let content: String
    let split: Bool
    let visible: String
    var projection: String { split ? "a.uuid_0, a.uuid_1" : "a.uuid, NULL" }

    init?(_ db: Connection) throws {
      let tables = try listTables(db: db)
      guard tables.isSuperset(of: ["assets", "groups", "ga"]) else { return nil }
      let assets = try tableColumns(db: db, table: "assets")
      let groups = try tableColumns(db: db, table: "groups")
      guard let column = ["content_string", "normalized_string"].first(where: groups.contains)
      else { return nil }
      content = column
      split = assets.isSuperset(of: ["uuid_0", "uuid_1"])
      guard split || assets.contains("uuid") else { return nil }
      let flags = [
        "hidden", "is_hidden", "trashed", "is_trashed", "trashed_state", "deleted", "is_deleted",
      ]
      let checks =
        flags.filter(assets.contains).map { "a.\($0) = 0" }
        + ["trashed_date", "deleted_date", "deletion_date"].filter(assets.contains).map {
          "a.\($0) IS NULL"
        }
      visible = checks.isEmpty ? "1" : checks.joined(separator: " AND ")
    }

    func uuid(_ row: [Binding?]) -> String? {
      if split {
        guard let low = row[0] as? Int64, let high = row[1] as? Int64 else { return nil }
        var halves = (low.littleEndian, high.littleEndian)
        return withUnsafeBytes(of: &halves) { buffer in
          UUID(uuid: buffer.loadUnaligned(as: uuid_t.self)).uuidString
        }
      }
      guard let raw = row[0] as? String, raw.utf8.count == 36 else { return nil }
      return UUID(uuidString: raw)?.uuidString
    }

    func scope(_ targets: ArraySlice<UUID>) -> (String, [Binding?]) {
      if !split {
        // NOCASE would force a scan when Photos provides a binary UUID index.
        let values = targets.flatMap { [$0.uuidString, $0.uuidString.lowercased()] }
        let params = Array(repeating: "?", count: values.count).joined(separator: ",")
        return ("a.uuid IN (\(params))", values.map { $0 as Binding? })
      }
      let pairs = Array(repeating: "(a.uuid_0 = ? AND a.uuid_1 = ?)", count: targets.count)
      var values: [Binding?] = []
      for target in targets {
        var bytes = target.uuid
        withUnsafeBytes(of: &bytes) { buffer in
          values.append(Int64(littleEndian: buffer.loadUnaligned(as: Int64.self)))
          values.append(
            Int64(littleEndian: buffer.loadUnaligned(fromByteOffset: 8, as: Int64.self)))
        }
      }
      return (pairs.joined(separator: " OR "), values)
    }
  }

  /// Even the archive supplies its PhotoKit selection. Empty and malformed
  /// target lists must never turn a scoped preview into an unfiltered read.
  static func loadPSISearchTokens(
    photosSQLitePath: String,
    targetUUIDs: Set<String>, archive: Bool = false
  ) -> [String: [String]] {
    guard !photosSQLitePath.isEmpty, !Task.isCancelled, !targetUUIDs.isEmpty,
      archive || targetUUIDs.count <= 500
    else { return [:] }
    let targets = targetUUIDs.compactMap { $0.utf8.count == 36 ? UUID(uuidString: $0) : nil }
    guard targets.count == targetUUIDs.count else { return [:] }
    let deadline = archive ? nil : ContinuousClock.now.advanced(by: .milliseconds(200))
    return
      (try? withSearchDB(psiPath(photosSQLitePath), deadline: deadline) {
        db -> [String: [String]] in
        guard let psi = try PSI(db) else { return [:] }
        var buckets: [String: [String]] = [:]
        var seen: [String: Set<String>] = [:]
        // Keep the number of parameters and the expression depth below SQLite limits.
        for offset in stride(from: 0, to: targets.count, by: 200) {
          try Task.checkCancellation()
          let batch = targets[offset..<min(offset + 200, targets.count)]
          let (scope, values) = psi.scope(batch)
          let cap = archive ? "" : "LIMIT \(batch.count * 256)"
          let sql = """
            SELECT \(psi.projection), g.\(psi.content)
            FROM assets a JOIN ga ON ga.assetid = a.rowid
            JOIN groups g ON g.rowid = ga.groupid
            WHERE (\(scope)) AND \(psi.visible)
              AND length(CAST(g.\(psi.content) AS BLOB)) BETWEEN 2 AND 1024
            \(cap)
            """
          let rows = try db.prepare(sql, values)
          while let row = try rows.failableNext() {
            guard let uuid = psi.uuid(row), let raw = row[2] as? String,
              (buckets[uuid]?.count ?? 0) < 24
            else { continue }
            let cleaned = raw.replacingOccurrences(of: "\u{0000}", with: " ")
              .trimmingCharacters(in: .whitespacesAndNewlines)
            guard cleaned.count >= 2, cleaned.count <= 80,
              seen[uuid, default: []].insert(cleaned.lowercased()).inserted
            else { continue }
            buckets[uuid, default: []].append(cleaned)
          }
        }
        return buckets
      }) ?? [:]
  }

  private static func indexMatches(_ db: Connection, terms: [String]) throws -> [String] {
    guard let psi = try PSI(db) else { return [] }
    var intersection: Set<Int64>?
    var union = Set<Int64>()
    for term in terms {
      try Task.checkCancellation()
      let rows = try db.prepare(
        """
        SELECT DISTINCT ga.assetid FROM groups g JOIN ga ON ga.groupid = g.rowid
        WHERE instr(lower(g.\(psi.content)), ?) > 0 LIMIT 2000
        """, term)
      var ids = Set<Int64>()
      while let row = try rows.failableNext() {
        if let id = row[0] as? Int64 { ids.insert(id) }
      }
      intersection = intersection?.intersection(ids) ?? ids
      union.formUnion(ids)
    }
    // Retain the existing multi-term preference, then fall back to any matching term.
    let common = intersection ?? []
    let ids = (common.isEmpty ? union : common).sorted().prefix(400)
    guard !ids.isEmpty else { return [] }
    let params = Array(repeating: "?", count: ids.count).joined(separator: ",")
    let rows = try db.prepare(
      """
      SELECT \(psi.projection) FROM assets a
      WHERE a.rowid IN (\(params)) AND \(psi.visible)
      """, ids.map { $0 as Binding? })
    var result: [String] = []
    while let row = try rows.failableNext() {
      if let uuid = psi.uuid(row) { result.append(uuid) }
    }
    return result
  }

  private static func visibleMatches(
    _ db: Connection, candidates: [String], term: String, limit: Int
  ) throws -> [String] {
    let tables = try listTables(db: db)
    guard let table = ["ZASSET", "ZGENERICASSET"].first(where: tables.contains) else { return [] }
    let assets = try tableColumns(db: db, table: table)
    guard assets.contains("ZUUID") else { return [] }
    let visibility = visibilitySQL(columns: assets, alias: "a")
    var result: [String] = []
    var seen = Set<String>()
    // A stale PSI hit is never authority to disclose a removed or hidden photo.
    if !candidates.isEmpty {
      let values = candidates.flatMap { [$0, $0.lowercased()] }
      let params = Array(repeating: "?", count: values.count).joined(separator: ",")
      let rows = try db.prepare(
        """
        SELECT UPPER(a.ZUUID) FROM \(table) a WHERE a.ZUUID IN (\(params))
        GROUP BY UPPER(a.ZUUID) HAVING count(*) = 1 AND min(\(visibility)) = 1
        LIMIT \(limit)
        """, values.map { $0 as Binding? })
      while let row = try rows.failableNext() {
        if let raw = row[0] as? String, seen.insert(raw.uppercased()).inserted {
          result.append(raw.uppercased())
        }
      }
    }
    guard result.count < limit, tables.contains("ZADDITIONALASSETATTRIBUTES") else { return result }
    let attrs = try tableColumns(db: db, table: "ZADDITIONALASSETATTRIBUTES")
    let join: String
    if assets.contains("ZADDITIONALATTRIBUTES") && attrs.contains("Z_PK") {
      join =
        "a.ZADDITIONALATTRIBUTES = attr.Z_PK"
        + (attrs.contains("ZASSET") ? " AND attr.ZASSET = a.Z_PK" : "")
    } else if attrs.contains("ZASSET") && assets.contains("Z_PK") {
      join = "attr.ZASSET = a.Z_PK"
    } else {
      return result
    }
    let attributesVisible = visibilitySQL(columns: attrs, alias: "attr")
    var columns = ["ZTITLE", "ZORIGINALFILENAME"].filter(attrs.contains).map {
      "COALESCE(attr.\($0), '')"
    }
    var descriptionJoin = ""
    if tables.contains("ZASSETDESCRIPTION"), attrs.contains("ZASSETDESCRIPTION") {
      let descriptions = try tableColumns(db: db, table: "ZASSETDESCRIPTION")
      if descriptions.isSuperset(of: ["ZLONGDESCRIPTION", "Z_PK"]) {
        let visible = visibilitySQL(columns: descriptions, alias: "d")
        columns.append("COALESCE(d.ZLONGDESCRIPTION, '')")
        descriptionJoin =
          "LEFT JOIN ZASSETDESCRIPTION d ON d.Z_PK = attr.ZASSETDESCRIPTION AND \(visible)"
      }
    }
    guard !columns.isEmpty else { return result }
    let order = assets.contains("ZDATECREATED") ? "ORDER BY a.ZDATECREATED DESC" : ""
    let rows = try db.prepare(
      """
      SELECT a.ZUUID FROM \(table) a
      LEFT JOIN ZADDITIONALASSETATTRIBUTES attr ON \(join) AND \(attributesVisible)
      \(descriptionJoin)
      WHERE \(visibility) AND length(a.ZUUID) = 36
        AND instr(lower(\(columns.joined(separator: " || ' ' || "))), ?) > 0
      \(order) LIMIT \(limit)
      """, term)
    while let row = try rows.failableNext(), result.count < limit {
      guard let raw = row[0] as? String, let uuid = UUID(uuidString: raw)?.uuidString,
        seen.insert(uuid).inserted
      else { continue }
      result.append(uuid)
    }
    return result
  }
}
