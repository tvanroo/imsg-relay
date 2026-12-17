import Foundation
import RelayCore
import SQLite

#if canImport(SQLite3)
  import SQLite3
#else
  import SQLiteSwiftCSQLite
#endif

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
  func metadataForArchive(for uuids: [String]) async -> (
    records: [String: PhotosMetadataRecord], overallStatus: MetadataEnrichmentStatus
  )
  func searchMatchingUUIDs(query: String, limit: Int) async -> [String]
}

extension PhotosMetadataProviding {
  public func metadataForArchive(for uuids: [String]) async -> (
    records: [String: PhotosMetadataRecord], overallStatus: MetadataEnrichmentStatus
  ) {
    await metadataByUUID(for: uuids)
  }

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
    Self.readMetadata(databasePath: databasePath, uuids: uuids, archive: false)
  }

  /// The archive caller supplies its own PhotoKit selection, including any hidden assets.
  public func metadataForArchive(for uuids: [String]) async -> (
    records: [String: PhotosMetadataRecord], overallStatus: MetadataEnrichmentStatus
  ) {
    Self.readMetadata(databasePath: databasePath, uuids: uuids, archive: true)
  }

  private final class Budget {
    let end = ContinuousClock.now.advanced(by: .milliseconds(200))
  }

  private static func readMetadata(databasePath: String, uuids: [String], archive: Bool) -> (
    records: [String: PhotosMetadataRecord], overallStatus: MetadataEnrichmentStatus
  ) {
    guard !databasePath.isEmpty, FileManager.default.fileExists(atPath: databasePath) else {
      return ([:], .databaseUnavailable(reason: "Photos.sqlite not found at \(databasePath)"))
    }

    guard !uuids.isEmpty, !Task.isCancelled else { return ([:], .notRequested) }
    guard
      archive
        || (uuids.count <= 500
          && uuids.allSatisfy({ $0.utf8.count == 36 && UUID(uuidString: $0) != nil }))
    else { return ([:], .notRequested) }
    let normalizedTargetUUIDs = Set(uuids.map { $0.uppercased() })
    let db: Connection
    do {
      db = try Connection(databasePath, readonly: true)
      db.busyTimeout = archive ? 3 : 0.025
      try db.execute("PRAGMA query_only = ON; PRAGMA trusted_schema = OFF; BEGIN DEFERRED;")
    } catch {
      return ([:], .databaseUnavailable(reason: error.localizedDescription))
    }

    let budget = Budget()
    if !archive {
      sqlite3_limit(db.handle, SQLITE_LIMIT_LENGTH, 2 * 1024 * 1024)
      sqlite3_progress_handler(
        db.handle, 500,
        { context in
          guard let context else { return 1 }
          let end = Unmanaged<Budget>.fromOpaque(context).takeUnretainedValue().end
          return Task.isCancelled || ContinuousClock.now >= end ? 1 : 0
        }, Unmanaged.passUnretained(budget).toOpaque())
    }
    defer {
      sqlite3_progress_handler(db.handle, 0, nil, nil)
      withExtendedLifetime(budget) {}
    }

    do {
      let version = try db.scalar("PRAGMA data_version") as? Int64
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

      guard assetCols.contains("ZUUID"), assetCols.contains("Z_PK"), attrCols.contains("Z_PK")
      else {
        return ([:], .schemaUnsupported(details: "Expected ZUUID/Z_PK columns missing"))
      }

      var psiIDs = normalizedTargetUUIDs
      let selected: Set<Int64>?
      if archive && normalizedTargetUUIDs.count > 500 {
        selected = nil
      } else {
        let matches = try selectedAssets(
          db: db, table: assetTable, columns: assetCols,
          uuids: normalizedTargetUUIDs, archive: archive)
        selected = Set(matches.keys)
        psiIDs = Set(matches.values)
        if matches.isEmpty { return ([:], .enriched) }
      }
      // Join condition between asset table and ZADDITIONALASSETATTRIBUTES varies slightly by macOS schema
      let joinClause: String
      if assetCols.contains("ZADDITIONALATTRIBUTES") {
        joinClause =
          "a.ZADDITIONALATTRIBUTES = attr.Z_PK"
          + (!archive && attrCols.contains("ZASSET") ? " AND attr.ZASSET = a.Z_PK" : "")
      } else if attrCols.contains("ZASSET") {
        joinClause = "attr.ZASSET = a.Z_PK"
      } else {
        return ([:], .schemaUnsupported(details: "No asset<->attributes FK found"))
      }

      let assetFilter = filter("a.Z_PK", keys: selected)
      let attributesVisible = archive ? "1" : visibilitySQL(columns: attrCols, alias: "attr")
      let titleSelect = attrCols.contains("ZTITLE") ? "attr.ZTITLE" : "NULL"
      let hasDescriptionJoin =
        (descTable != nil) && attrCols.contains("ZASSETDESCRIPTION")
        && descCols.contains("ZLONGDESCRIPTION")
      let captionSelect: String
      let descJoinClause: String
      if hasDescriptionJoin, let descTable {
        captionSelect = "d.ZLONGDESCRIPTION"
        let visible = archive ? "1" : visibilitySQL(columns: descCols, alias: "d")
        descJoinClause =
          "LEFT JOIN \(descTable) d ON d.Z_PK = attr.ZASSETDESCRIPTION AND \(visible)"
      } else {
        captionSelect = "NULL"
        descJoinClause = ""
      }

      var results: [String: PhotosMetadataRecord] = [:]

      let query = """
        SELECT a.Z_PK, a.ZUUID, attr.Z_PK, \(titleSelect), \(captionSelect)
        FROM \(assetTable) a
        LEFT JOIN ZADDITIONALASSETATTRIBUTES attr ON \(joinClause) AND \(attributesVisible)
        \(descJoinClause)
        WHERE a.ZUUID IS NOT NULL AND \(assetFilter.sql)
        """

      // Only read related rows for the selected primary keys. The archive path can
      // still process more than 500 assets without a per-asset round trip.
      var attrIDs: Set<Int64>?
      if let selected {
        let ids = try db.prepare(
          """
          SELECT attr.Z_PK FROM \(assetTable) a
          JOIN ZADDITIONALASSETATTRIBUTES attr ON \(joinClause) AND \(attributesVisible)
          WHERE \(assetFilter.sql)
          """, assetFilter.bindings)
        var attrs = Set<Int64>()
        while let row = try ids.failableNext() {
          if let id = row[0] as? Int64 { attrs.insert(id) }
          guard attrs.count <= selected.count else { return ([:], .notRequested) }
        }
        attrIDs = attrs
      }
      let keywordMap = try loadKeywordsByAttrPK(
        db: db, tables: tables, keys: attrIDs, archive: archive)
      let facesMap = try loadFaceRegionsByAssetPK(
        db: db, tables: tables, keys: selected, archive: archive)
      try Task.checkCancellation()
      let assets = try db.prepare(query, assetFilter.bindings)
      let psiMap = loadPSISearchTokens(
        photosSQLitePath: databasePath, targetUUIDs: psiIDs, archive: archive)
      while let row = try assets.failableNext() {
        try Task.checkCancellation()
        guard let assetPK = row[0] as? Int64, let rawUUID = row[1] as? String else { continue }
        let uuid = rawUUID.uppercased()
        guard normalizedTargetUUIDs.contains(uuid) else { continue }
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

      try db.execute("COMMIT")
      if !archive, try db.scalar("PRAGMA data_version") as? Int64 != version {
        return ([:], .databaseUnavailable(reason: "Photo library changed"))
      }
      return (results, .enriched)
    } catch is CancellationError {
      return ([:], .notRequested)
    } catch {
      let interrupted = [SQLITE_BUSY, SQLITE_LOCKED, SQLITE_INTERRUPT].contains(
        sqlite3_errcode(db.handle))
      if !archive && (interrupted || Task.isCancelled || ContinuousClock.now >= budget.end) {
        return ([:], .databaseUnavailable(reason: "Photos metadata lookup interrupted"))
      }
      return ([:], .schemaUnsupported(details: error.localizedDescription))
    }
  }

  static func visibilitySQL(columns: Set<String>, alias: String) -> String {
    let columns = Set(columns.map { $0.uppercased() })
    let flags = [
      "ZHIDDEN", "ZISHIDDEN", "ZTRASHEDSTATE", "ZTRASHED", "ZISTRASHED",
      "ZDELETED", "ZISDELETED", "ZDETACHED", "ZISDETACHED", "ZISLOCKED", "ZLOCKED",
      "ZISPRIVATE", "ZPRIVATE", "ZISREMOVED", "ZREMOVED",
    ]
    var checks = flags.filter { columns.contains($0) }.map { "\(alias).\($0) = 0" }
    checks += ["ZTRASHEDDATE", "ZDELETEDDATE", "ZDELETIONDATE"].filter { columns.contains($0) }
      .map { "\(alias).\($0) IS NULL" }
    return checks.isEmpty ? "1" : checks.joined(separator: " AND ")
  }

  // Match both UUID forms with an ordinary ZUUID index. Check conflicts before
  // applying visibility, including an otherwise hidden twin.
  private static func selectedAssets(
    db: Connection, table: String, columns: Set<String>,
    uuids: Set<String>, archive: Bool
  ) throws -> [Int64: String] {
    let visible = archive ? "1" : visibilitySQL(columns: columns, alias: "a")
    let values = Array(uuids)
    var ids = [Int64: String]()
    for start in stride(from: 0, to: values.count, by: 400) {
      let chunk = values[start...].prefix(400)
      let both = Set(chunk.flatMap { [$0, $0.lowercased()] })
      let parameters = Array(repeating: "?", count: both.count).joined(separator: ",")
      let sql = """
        SELECT min(a.Z_PK), UPPER(a.ZUUID) FROM \(table) a
        WHERE a.ZUUID IN (\(parameters))
        GROUP BY UPPER(a.ZUUID) HAVING count(*) = 1 AND min(\(visible)) = 1
        """
      let rows = try db.prepare(sql, both.map { $0 as Binding? })
      while let row = try rows.failableNext() {
        if let id = row[0] as? Int64, id > 0, let uuid = row[1] as? String, uuids.contains(uuid) {
          ids[id] = uuid
        }
      }
    }
    return ids
  }

  private static func filter(_ field: String, keys: Set<Int64>?) -> (
    sql: String, bindings: [Binding?]
  ) {
    guard let keys else { return ("1", []) }
    guard !keys.isEmpty else { return ("0", []) }
    let parameters = Array(repeating: "?", count: keys.count).joined(separator: ",")
    return ("\(field) IN (\(parameters))", keys.map { $0 as Binding? })
  }
}

extension LivePhotosSQLiteEnricher {
  static func listTables(db: Connection) throws -> Set<String> {
    var names: Set<String> = []
    let rows = try db.prepare("SELECT name FROM sqlite_master WHERE type = 'table'")
    while let row = try rows.failableNext() {
      if let name = row[0] as? String { names.insert(name) }
    }
    return names
  }

  static func tableColumns(db: Connection, table: String) throws -> Set<String> {
    var cols: Set<String> = []
    let rows = try db.prepare("SELECT name FROM pragma_table_xinfo(?)", table)
    while let row = try rows.failableNext() {
      if let col = row[0] as? String { cols.insert(col) }
    }
    return cols
  }

  private static func loadKeywordsByAttrPK(
    db: Connection, tables: Set<String>, keys: Set<Int64>?, archive: Bool
  ) throws -> [Int64: [String]] {
    guard tables.contains("ZKEYWORD") else { return [:] }
    let keywordCols = try tableColumns(db: db, table: "ZKEYWORD")
    guard keywordCols.contains("Z_PK"), keywordCols.contains("ZTITLE") else { return [:] }

    // Find CoreData many-to-many join table matching Z_%KEYWORDS
    let joinTables = tables.filter { $0.hasPrefix("Z_") && $0.hasSuffix("KEYWORDS") }.sorted()
    guard let joinTable = joinTables.first, safeIdentifier(joinTable) else { return [:] }
    let joinCols = try tableColumns(db: db, table: joinTable)

    guard
      let attrCol = joinCols.first(where: { $0.contains("ASSETATTRIBUTES") }),
      let kwCol = joinCols.first(where: { $0.contains("KEYWORDS") }),
      safeIdentifier(attrCol), safeIdentifier(kwCol)
    else {
      return [:]
    }

    var map: [Int64: [String]] = [:]
    let targets = filter("j.\(attrCol)", keys: keys)
    let visible = archive ? "1" : visibilitySQL(columns: keywordCols, alias: "k")
    let linked = archive ? "1" : visibilitySQL(columns: joinCols, alias: "j")
    let sql = """
      SELECT j.\(attrCol), k.ZTITLE
      FROM \(joinTable) j
      JOIN ZKEYWORD k ON k.Z_PK = j.\(kwCol)
      WHERE k.ZTITLE IS NOT NULL AND \(targets.sql) AND \(visible) AND \(linked)
      """
    let rows = try db.prepare(sql, targets.bindings)
    while let row = try rows.failableNext() {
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
    keys: Set<Int64>?, archive: Bool
  ) throws -> [Int64: [FaceRegion]] {
    guard tables.contains("ZDETECTEDFACE"),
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
    let targets = filter("f.\(assetFK)", keys: keys)
    let hiddenFilter =
      faceCols.contains("ZHIDDEN") ? "AND (f.ZHIDDEN IS NULL OR f.ZHIDDEN = 0)" : ""

    let faceVisible = archive ? "1" : visibilitySQL(columns: faceCols, alias: "f")
    let personVisible = archive ? "1" : visibilitySQL(columns: personCols, alias: "p")
    let sql = """
      SELECT f.\(assetFK), p.\(nameCol), \(uuidExpr), f.ZCENTERX, f.ZCENTERY, f.ZSIZE, \(widthExpr), \(heightExpr)
      FROM ZDETECTEDFACE f
      JOIN ZPERSON p ON p.Z_PK = f.\(personFK)
      WHERE f.\(assetFK) IS NOT NULL
        AND p.\(nameCol) IS NOT NULL
        AND \(targets.sql) AND \(faceVisible) AND \(personVisible) \(hiddenFilter)
      """

    var map: [Int64: [FaceRegion]] = [:]
    let rows = try db.prepare(sql, targets.bindings)
    while let row = try rows.failableNext() {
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

  private static func safeIdentifier(_ value: String) -> Bool {
    value.utf8.allSatisfy { (65...90).contains($0) || (48...57).contains($0) || $0 == 95 }
  }

  private static func numericDouble(_ val: Binding?) -> Double? {
    if let d = val as? Double { return d }
    if let i = val as? Int64 { return Double(i) }
    return nil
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
