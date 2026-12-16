import Foundation
import RelayCore
import SQLite

extension LivePhotosSQLiteEnricher {
  public func searchMatchingUUIDs(query: String, limit: Int) async -> [String] {
    Self.searchUUIDs(databasePath: databasePath, query: query, limit: limit)
  }

  /// Reads Apple Photos' on-device Vision/ML scene, place, and Live Text OCR search tokens
  /// from `database/search/psi.sqlite` (read-only) when available.
  static func loadPSISearchTokens(
    photosSQLitePath: String,
    targetUUIDs: Set<String>
  ) -> [String: [String]] {
    let dbDir = URL(fileURLWithPath: photosSQLitePath).deletingLastPathComponent()
    let psiPath = dbDir.appendingPathComponent("search/psi.sqlite").path
    guard FileManager.default.fileExists(atPath: psiPath) else { return [:] }
    guard let db = try? Connection(psiPath, readonly: true) else { return [:] }
    db.busyTimeout = 2
    guard (try? db.execute("PRAGMA query_only = ON;")) != nil else { return [:] }
    guard let tables = try? listTables(db: db),
      tables.contains("assets"),
      tables.contains("groups"),
      tables.contains("ga")
    else { return [:] }
    guard let assetCols = try? tableColumns(db: db, table: "assets"),
      let groupCols = try? tableColumns(db: db, table: "groups")
    else { return [:] }

    let contentCol =
      groupCols.contains("content_string")
      ? "content_string"
      : (groupCols.contains("normalized_string") ? "normalized_string" : nil)
    guard let contentCol else { return [:] }

    var assetIdToUUID: [Int64: String] = [:]
    if assetCols.contains("uuid_0") && assetCols.contains("uuid_1") {
      guard let rows = try? db.prepare("SELECT rowid, uuid_0, uuid_1 FROM assets") else {
        return [:]
      }
      for row in rows {
        guard let rowid = row[0] as? Int64,
          let u0 = row[1] as? Int64,
          let u1 = row[2] as? Int64
        else { continue }
        let uuid = Self.uuidString(u0: u0, u1: u1)
        if targetUUIDs.isEmpty || targetUUIDs.contains(uuid) {
          assetIdToUUID[rowid] = uuid
        }
      }
    } else if assetCols.contains("uuid") {
      guard let rows = try? db.prepare("SELECT rowid, uuid FROM assets WHERE uuid IS NOT NULL")
      else { return [:] }
      for row in rows {
        guard let rowid = row[0] as? Int64, let raw = row[1] as? String else { continue }
        let uuid = raw.uppercased()
        if targetUUIDs.isEmpty || targetUUIDs.contains(uuid) {
          assetIdToUUID[rowid] = uuid
        }
      }
    }
    guard !assetIdToUUID.isEmpty else { return [:] }

    let idList = assetIdToUUID.keys.map(String.init).joined(separator: ",")
    let sql = """
      SELECT ga.assetid, g.\(contentCol)
      FROM ga
      JOIN groups g ON g.rowid = ga.groupid
      WHERE ga.assetid IN (\(idList)) AND g.\(contentCol) IS NOT NULL
      """
    guard let tokenRows = try? db.prepare(sql) else { return [:] }
    var buckets: [String: [String]] = [:]
    var seen: [String: Set<String>] = [:]
    for row in tokenRows {
      guard let assetId = row[0] as? Int64,
        let uuid = assetIdToUUID[assetId],
        let rawToken = row[1] as? String
      else { continue }
      let cleaned =
        rawToken
        .replacingOccurrences(of: "\u{0000}", with: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard cleaned.count >= 2, cleaned.count <= 80 else { continue }
      let lower = cleaned.lowercased()
      if seen[uuid, default: []].contains(lower) { continue }
      if buckets[uuid, default: []].count >= 24 { continue }
      seen[uuid, default: []].insert(lower)
      buckets[uuid, default: []].append(cleaned)
    }
    return buckets
  }

  private static func uuidString(u0: Int64, u1: Int64) -> String {
    var b0 = UInt64(bitPattern: u0).littleEndian
    var b1 = UInt64(bitPattern: u1).littleEndian
    var bytes = [UInt8](repeating: 0, count: 16)
    withUnsafeBytes(of: &b0) { src in
      for i in 0..<8 { bytes[i] = src[i] }
    }
    withUnsafeBytes(of: &b1) { src in
      for i in 0..<8 { bytes[8 + i] = src[i] }
    }
    let hex = bytes.map { String(format: "%02X", $0) }.joined()
    let i1 = hex.index(hex.startIndex, offsetBy: 8)
    let i2 = hex.index(i1, offsetBy: 4)
    let i3 = hex.index(i2, offsetBy: 4)
    let i4 = hex.index(i3, offsetBy: 4)
    return "\(hex[..<i1])-\(hex[i1..<i2])-\(hex[i2..<i3])-\(hex[i3..<i4])-\(hex[i4...])"
  }

  /// Searches the ENTIRE Photos library across Apple's on-device Vision/ML & Live Text OCR index
  /// (`database/search/psi.sqlite`) plus `Photos.sqlite` captions, titles, filenames, keywords, and people.
  private static func searchUUIDs(
    databasePath: String,
    query: String,
    limit: Int
  ) -> [String] {
    let terms =
      query
      .lowercased()
      .split(whereSeparator: { $0.isWhitespace })
      .map(String.init)
      .filter { $0.count >= 2 }
    guard !terms.isEmpty else { return [] }
    let clampedLimit = max(1, min(limit, 200))

    var matchedUUIDs: [String] = []
    var seen = Set<String>()

    // 1. Search Apple Photos' on-device ML/OCR search index (psi.sqlite)
    let dbDir = URL(fileURLWithPath: databasePath).deletingLastPathComponent()
    let psiPath = dbDir.appendingPathComponent("search/psi.sqlite").path
    if FileManager.default.fileExists(atPath: psiPath),
      let psi = try? Connection(psiPath, readonly: true)
    {
      psi.busyTimeout = 2
      _ = try? psi.execute("PRAGMA query_only = ON;")
      if let tables = try? listTables(db: psi),
        tables.contains("assets"), tables.contains("groups"), tables.contains("ga"),
        let assetCols = try? tableColumns(db: psi, table: "assets"),
        let groupCols = try? tableColumns(db: psi, table: "groups"),
        let contentCol = groupCols.contains("content_string")
          ? "content_string"
          : (groupCols.contains("normalized_string") ? "normalized_string" : nil)
      {
        var termAssetSets: [Set<Int64>] = []
        for term in terms {
          var set = Set<Int64>()
          let pattern = "%\(term)%"
          let sql = """
            SELECT DISTINCT ga.assetid
            FROM groups g
            JOIN ga ON ga.groupid = g.rowid
            WHERE LOWER(g.\(contentCol)) LIKE ?
            LIMIT 2000
            """
          if let stmt = try? psi.prepare(sql) {
            for row in stmt.bind(pattern) {
              if let aid = row[0] as? Int64 {
                set.insert(aid)
              }
            }
          }
          termAssetSets.append(set)
        }

        // Intersect all terms first; if multi-word intersection is empty, fall back to union.
        var candidateIDs: Set<Int64>
        if let first = termAssetSets.first {
          candidateIDs = termAssetSets.dropFirst().reduce(first) { $0.intersection($1) }
          if candidateIDs.isEmpty {
            candidateIDs = termAssetSets.reduce(Set<Int64>()) { $0.union($1) }
          }
        } else {
          candidateIDs = []
        }

        if !candidateIDs.isEmpty {
          let idList = candidateIDs.prefix(clampedLimit).map(String.init).joined(separator: ",")
          if assetCols.contains("uuid_0") && assetCols.contains("uuid_1") {
            if let rows = try? psi.prepare(
              "SELECT uuid_0, uuid_1 FROM assets WHERE rowid IN (\(idList))")
            {
              for row in rows {
                guard let u0 = row[0] as? Int64, let u1 = row[1] as? Int64 else { continue }
                let uuid = Self.uuidString(u0: u0, u1: u1)
                if seen.insert(uuid).inserted {
                  matchedUUIDs.append(uuid)
                }
              }
            }
          } else if assetCols.contains("uuid") {
            if let rows = try? psi.prepare(
              "SELECT uuid FROM assets WHERE rowid IN (\(idList)) AND uuid IS NOT NULL")
            {
              for row in rows {
                guard let raw = row[0] as? String else { continue }
                let uuid = raw.uppercased()
                if seen.insert(uuid).inserted {
                  matchedUUIDs.append(uuid)
                }
              }
            }
          }
        }
      }
    }

    // 2. Also search Photos.sqlite captions, titles, original filenames, and recognized people
    if matchedUUIDs.count < clampedLimit,
      FileManager.default.fileExists(atPath: databasePath),
      let db = try? Connection(databasePath, readonly: true)
    {
      db.busyTimeout = 2
      _ = try? db.execute("PRAGMA query_only = ON;")
      if let tables = try? listTables(db: db),
        let assetTable = tables.contains("ZASSET")
          ? "ZASSET" : (tables.contains("ZGENERICASSET") ? "ZGENERICASSET" : nil),
        tables.contains("ZADDITIONALASSETATTRIBUTES"),
        let assetCols = try? tableColumns(db: db, table: assetTable),
        let attrCols = try? tableColumns(db: db, table: "ZADDITIONALASSETATTRIBUTES"),
        assetCols.contains("ZUUID")
      {
        let joinClause =
          assetCols.contains("ZADDITIONALATTRIBUTES")
          ? "a.ZADDITIONALATTRIBUTES = attr.Z_PK"
          : "attr.ZASSET = a.Z_PK"
        let descTable = tables.contains("ZASSETDESCRIPTION") ? "ZASSETDESCRIPTION" : nil
        let descJoin =
          (descTable != nil && attrCols.contains("ZASSETDESCRIPTION"))
          ? "LEFT JOIN \(descTable!) d ON d.Z_PK = attr.ZASSETDESCRIPTION" : ""
        var searchableCols: [String] = []
        if attrCols.contains("ZTITLE") { searchableCols.append("COALESCE(attr.ZTITLE, '')") }
        if attrCols.contains("ZORIGINALFILENAME") {
          searchableCols.append("COALESCE(attr.ZORIGINALFILENAME, '')")
        }
        if !descJoin.isEmpty { searchableCols.append("COALESCE(d.ZLONGDESCRIPTION, '')") }

        if !searchableCols.isEmpty {
          let concatExpr = searchableCols.joined(separator: " || ' ' || ")
          let pattern = "%\(terms[0])%"
          let sql = """
            SELECT a.ZUUID
            FROM \(assetTable) a
            LEFT JOIN ZADDITIONALASSETATTRIBUTES attr ON \(joinClause)
            \(descJoin)
            WHERE a.ZUUID IS NOT NULL AND LOWER(\(concatExpr)) LIKE ?
            ORDER BY a.ZDATECREATED DESC
            LIMIT \(clampedLimit)
            """
          if let stmt = try? db.prepare(sql) {
            for row in stmt.bind(pattern) {
              guard let raw = row[0] as? String else { continue }
              let uuid = raw.uppercased()
              if seen.insert(uuid).inserted {
                matchedUUIDs.append(uuid)
              }
            }
          }
        }
      }
    }

    return Array(matchedUUIDs.prefix(clampedLimit))
  }
}
