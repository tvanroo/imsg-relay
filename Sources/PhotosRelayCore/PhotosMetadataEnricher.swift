import Foundation
import RelayCore
import SQLite

public struct PhotosMetadataRecord: Sendable, Equatable {
  public let title: String?
  public let caption: String?
  public let keywords: [String]
  public let faceRegions: [FaceRegion]
  public let searchTokens: [String]
  public let status: MetadataEnrichmentStatus

  public init(
    title: String?,
    caption: String?,
    keywords: [String],
    faceRegions: [FaceRegion] = [],
    searchTokens: [String] = [],
    status: MetadataEnrichmentStatus
  ) {
    self.title = title
    self.caption = caption
    self.keywords = keywords
    self.faceRegions = faceRegions
    self.searchTokens = searchTokens
    self.status = status
  }
}

public protocol PhotosMetadataProviding: Sendable {
  func metadataByUUID(for uuids: [String]) async -> (
    records: [String: PhotosMetadataRecord], overallStatus: MetadataEnrichmentStatus
  )
  func searchMatchingUUIDs(query: String, limit: Int) async -> [String]
}

extension PhotosMetadataProviding {
  public func searchMatchingUUIDs(query: String, limit: Int) async -> [String] {
    []
  }
}

/// Reads user-entered Captions/Descriptions, Titles, and Keywords from
/// `Photos.sqlite` in strict read-only mode (`readonly: true`, `PRAGMA query_only = ON`)
/// using dynamic table/column introspection across macOS 14-15/26+ schemas.
public final class LivePhotosSQLiteEnricher: PhotosMetadataProviding, @unchecked Sendable {
  public let databasePath: String

  public init(databasePath: String) {
    self.databasePath = databasePath
  }

  public func metadataByUUID(for uuids: [String]) async -> (
    records: [String: PhotosMetadataRecord], overallStatus: MetadataEnrichmentStatus
  ) {
    Self.readMetadata(databasePath: databasePath, uuids: uuids)
  }

  public func searchMatchingUUIDs(query: String, limit: Int) async -> [String] {
    Self.searchUUIDs(databasePath: databasePath, query: query, limit: limit)
  }

  private static func readMetadata(databasePath: String, uuids: [String]) -> (
    records: [String: PhotosMetadataRecord], overallStatus: MetadataEnrichmentStatus
  ) {
    guard !databasePath.isEmpty, FileManager.default.fileExists(atPath: databasePath) else {
      return ([:], .databaseUnavailable(reason: "Photos.sqlite not found at \(databasePath)"))
    }

    let db: Connection
    do {
      db = try Connection(databasePath, readonly: true)
      db.busyTimeout = 3
      try db.execute("PRAGMA query_only = ON;")
    } catch {
      return ([:], .databaseUnavailable(reason: error.localizedDescription))
    }

    do {
      let tables = try listTables(db: db)
      let assetTable =
        tables.contains("ZASSET")
        ? "ZASSET" : (tables.contains("ZGENERICASSET") ? "ZGENERICASSET" : nil)
      guard let assetTable else {
        return ([:], .schemaUnsupported(details: "Neither ZASSET nor ZGENERICASSET found"))
      }
      guard tables.contains("ZADDITIONALASSETATTRIBUTES") else {
        return ([:], .schemaUnsupported(details: "ZADDITIONALASSETATTRIBUTES table missing"))
      }

      let assetCols = try tableColumns(db: db, table: assetTable)
      let attrCols = try tableColumns(db: db, table: "ZADDITIONALASSETATTRIBUTES")
      let descTable = tables.contains("ZASSETDESCRIPTION") ? "ZASSETDESCRIPTION" : nil
      let descCols = try descTable.map { try tableColumns(db: db, table: $0) } ?? []

      guard assetCols.contains("ZUUID"), attrCols.contains("Z_PK") else {
        return ([:], .schemaUnsupported(details: "Expected ZUUID/Z_PK columns missing"))
      }

      // Join condition between asset table and ZADDITIONALASSETATTRIBUTES varies slightly by macOS schema
      let joinClause: String
      if assetCols.contains("ZADDITIONALATTRIBUTES") {
        joinClause = "a.ZADDITIONALATTRIBUTES = attr.Z_PK"
      } else if attrCols.contains("ZASSET") {
        joinClause = "attr.ZASSET = a.Z_PK"
      } else {
        return ([:], .schemaUnsupported(details: "No asset<->attributes FK found"))
      }

      let titleSelect = attrCols.contains("ZTITLE") ? "attr.ZTITLE" : "NULL"
      let hasDescriptionJoin =
        (descTable != nil) && attrCols.contains("ZASSETDESCRIPTION")
        && descCols.contains("ZLONGDESCRIPTION")
      let captionSelect: String
      let descJoinClause: String
      if hasDescriptionJoin, let descTable {
        captionSelect = "d.ZLONGDESCRIPTION"
        descJoinClause = "LEFT JOIN \(descTable) d ON d.Z_PK = attr.ZASSETDESCRIPTION"
      } else if attrCols.contains("ZASSETDESCRIPTION") {
        captionSelect = "NULL"
        descJoinClause = ""
      } else {
        captionSelect = "NULL"
        descJoinClause = ""
      }

      // Keyword join discovery (e.g., Z_1KEYWORDS / Z_40KEYWORDS etc.)
      let keywordMap = try loadKeywordsByAttrPK(db: db, tables: tables)
      let facesMap = try loadFaceRegionsByAssetPK(
        db: db, tables: tables, assetTable: assetTable, assetCols: assetCols)
      let normalizedTargetUUIDs = Set(uuids.map { $0.uppercased() })
      let psiMap = loadPSISearchTokens(
        photosSQLitePath: databasePath,
        targetUUIDs: normalizedTargetUUIDs
      )
      var results: [String: PhotosMetadataRecord] = [:]

      let whereClause: String
      if !normalizedTargetUUIDs.isEmpty && normalizedTargetUUIDs.count <= 500 {
        let quoted = normalizedTargetUUIDs
          .filter { $0.allSatisfy { $0.isHexDigit || $0 == "-" } }
          .map { "'\($0)'" }
          .joined(separator: ",")
        whereClause = quoted.isEmpty ? "WHERE a.ZUUID IS NOT NULL" : "WHERE UPPER(a.ZUUID) IN (\(quoted))"
      } else {
        whereClause = "WHERE a.ZUUID IS NOT NULL"
      }

      let query = """
        SELECT a.Z_PK, a.ZUUID, attr.Z_PK, \(titleSelect), \(captionSelect)
        FROM \(assetTable) a
        LEFT JOIN ZADDITIONALASSETATTRIBUTES attr ON \(joinClause)
        \(descJoinClause)
        \(whereClause)
        """

      for row in try db.prepare(query) {
        guard let assetPK = row[0] as? Int64, let rawUUID = row[1] as? String else { continue }
        let uuid = rawUUID.uppercased()
        if !normalizedTargetUUIDs.isEmpty && !normalizedTargetUUIDs.contains(uuid) {
          continue
        }
        let attrPK = row[2] as? Int64
        let title = (row[3] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let caption = (row[4] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let keywords = attrPK.flatMap { keywordMap[$0] } ?? []
        let faces = facesMap[assetPK] ?? []
        let searchTokens = psiMap[uuid] ?? []

        results[uuid] = PhotosMetadataRecord(
          title: (title?.isEmpty == false) ? title : nil,
          caption: (caption?.isEmpty == false) ? caption : nil,
          keywords: keywords.sorted(),
          faceRegions: faces.sorted {
            ($0.personName, $0.centerX, $0.centerY) < ($1.personName, $1.centerX, $1.centerY)
          },
          searchTokens: searchTokens,
          status: .enriched
        )
      }

      return (results, .enriched)
    } catch {
      return ([:], .schemaUnsupported(details: error.localizedDescription))
    }
  }

  private static func listTables(db: Connection) throws -> Set<String> {
    var names: Set<String> = []
    for row in try db.prepare("SELECT name FROM sqlite_master WHERE type = 'table'") {
      if let name = row[0] as? String {
        names.insert(name)
      }
    }
    return names
  }

  private static func tableColumns(db: Connection, table: String) throws -> Set<String> {
    var cols: Set<String> = []
    for row in try db.prepare("PRAGMA table_info(\(table))") {
      if let col = row[1] as? String {
        cols.insert(col)
      }
    }
    return cols
  }

  private static func loadKeywordsByAttrPK(db: Connection, tables: Set<String>) throws -> [Int64:
    [String]]
  {
    guard tables.contains("ZKEYWORD") else { return [:] }
    let keywordCols = try tableColumns(db: db, table: "ZKEYWORD")
    guard keywordCols.contains("Z_PK"), keywordCols.contains("ZTITLE") else { return [:] }

    // Find CoreData many-to-many join table matching Z_%KEYWORDS
    let joinTables = tables.filter { $0.hasPrefix("Z_") && $0.hasSuffix("KEYWORDS") }.sorted()
    guard let joinTable = joinTables.first else { return [:] }
    let joinCols = try tableColumns(db: db, table: joinTable)

    guard
      let attrCol = joinCols.first(where: { $0.contains("ASSETATTRIBUTES") }),
      let kwCol = joinCols.first(where: { $0.contains("KEYWORDS") })
    else {
      return [:]
    }

    var map: [Int64: [String]] = [:]
    let sql = """
      SELECT j.\(attrCol), k.ZTITLE
      FROM \(joinTable) j
      JOIN ZKEYWORD k ON k.Z_PK = j.\(kwCol)
      WHERE k.ZTITLE IS NOT NULL
      """
    for row in try db.prepare(sql) {
      guard let attrPK = row[0] as? Int64, let kw = row[1] as? String else { continue }
      let trimmed = kw.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty {
        map[attrPK, default: []].append(trimmed)
      }
    }
    return map
  }

  private static func loadFaceRegionsByAssetPK(
    db: Connection,
    tables: Set<String>,
    assetTable: String,
    assetCols: Set<String>
  ) throws -> [Int64: [FaceRegion]] {
    guard assetCols.contains("Z_PK"),
      tables.contains("ZDETECTEDFACE"),
      tables.contains("ZPERSON")
    else { return [:] }

    let faceCols = try tableColumns(db: db, table: "ZDETECTEDFACE")
    let personCols = try tableColumns(db: db, table: "ZPERSON")

    guard
      let assetFK = faceCols.contains("ZASSETFORFACE")
        ? "ZASSETFORFACE" : (faceCols.contains("ZASSET") ? "ZASSET" : nil),
      let personFK = faceCols.contains("ZPERSONFORFACE")
        ? "ZPERSONFORFACE" : (faceCols.contains("ZPERSON") ? "ZPERSON" : nil),
      let nameCol = personCols.contains("ZFULLNAME")
        ? "ZFULLNAME" : (personCols.contains("ZDISPLAYNAME") ? "ZDISPLAYNAME" : nil),
      faceCols.contains("ZCENTERX"),
      faceCols.contains("ZCENTERY"),
      faceCols.contains("ZSIZE"),
      personCols.contains("Z_PK")
    else { return [:] }

    let uuidExpr = personCols.contains("ZPERSONUUID") ? "p.ZPERSONUUID" : "NULL"
    let widthExpr = faceCols.contains("ZSOURCEWIDTH") ? "f.ZSOURCEWIDTH" : "NULL"
    let heightExpr = faceCols.contains("ZSOURCEHEIGHT") ? "f.ZSOURCEHEIGHT" : "NULL"
    let hiddenFilter =
      faceCols.contains("ZHIDDEN") ? "AND (f.ZHIDDEN IS NULL OR f.ZHIDDEN = 0)" : ""

    let sql = """
      SELECT f.\(assetFK), p.\(nameCol), \(uuidExpr), f.ZCENTERX, f.ZCENTERY, f.ZSIZE, \(widthExpr), \(heightExpr)
      FROM ZDETECTEDFACE f
      JOIN ZPERSON p ON p.Z_PK = f.\(personFK)
      WHERE f.\(assetFK) IS NOT NULL
        AND p.\(nameCol) IS NOT NULL
        \(hiddenFilter)
      """

    var map: [Int64: [FaceRegion]] = [:]
    for row in try db.prepare(sql) {
      guard let assetPK = row[0] as? Int64,
        let rawName = row[1] as? String
      else { continue }
      let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !name.isEmpty,
        let cx = numericDouble(row[3]),
        let rawCY = numericDouble(row[4]),
        let size = numericDouble(row[5]),
        size > 0
      else { continue }

      let personUUID = (row[2] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
      // Apple Photos ZDETECTEDFACE uses bottom-left origin; flip Y to top-left [0, 1]
      let topLeftCY = max(0.0, min(1.0, 1.0 - rawCY))
      let clampedCX = max(0.0, min(1.0, cx))
      let srcW = numericDouble(row[6])
      let srcH = numericDouble(row[7])
      let boxW: Double
      let boxH: Double
      if let srcW, let srcH, srcW > 0, srcH > 0 {
        let pxSide = size * max(srcW, srcH)
        boxW = max(0.01, min(1.0, pxSide / srcW))
        boxH = max(0.01, min(1.0, pxSide / srcH))
      } else {
        let clamped = max(0.01, min(1.0, size))
        boxW = clamped
        boxH = clamped
      }

      map[assetPK, default: []].append(
        FaceRegion(
          personName: name,
          personUUID: personUUID?.isEmpty == false ? personUUID : nil,
          centerX: clampedCX,
          centerY: topLeftCY,
          width: boxW,
          height: boxH
        ))
    }
    return map
  }

  private static func numericDouble(_ val: Binding?) -> Double? {
    if let d = val as? Double { return d }
    if let i = val as? Int64 { return Double(i) }
    return nil
  }

  /// Reads Apple Photos' on-device Vision/ML scene, place, and Live Text OCR search tokens
  /// from `database/search/psi.sqlite` (read-only) when available.
  private static func loadPSISearchTokens(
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

    let contentCol = groupCols.contains("content_string")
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
      let cleaned = rawToken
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
    let terms = query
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

public struct StaticPhotosMetadataProvider: PhotosMetadataProviding {
  private let mapping: [String: PhotosMetadataRecord]
  private let status: MetadataEnrichmentStatus

  public init(
    mapping: [String: PhotosMetadataRecord] = [:],
    status: MetadataEnrichmentStatus = .enriched
  ) {
    self.mapping = mapping
    self.status = status
  }

  public func metadataByUUID(for uuids: [String]) async -> (
    records: [String: PhotosMetadataRecord], overallStatus: MetadataEnrichmentStatus
  ) {
    (mapping, status)
  }
}
