import Foundation
import SQLite

public struct PhotosMetadataRecord: Sendable, Equatable {
  public let title: String?
  public let caption: String?
  public let keywords: [String]
  public let status: MetadataEnrichmentStatus

  public init(
    title: String?,
    caption: String?,
    keywords: [String],
    status: MetadataEnrichmentStatus
  ) {
    self.title = title
    self.caption = caption
    self.keywords = keywords
    self.status = status
  }
}

public protocol PhotosMetadataProviding: Sendable {
  func metadataByUUID(for uuids: [String]) async -> (
    records: [String: PhotosMetadataRecord], overallStatus: MetadataEnrichmentStatus
  )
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

      let normalizedTargetUUIDs = Set(uuids.map { $0.uppercased() })
      var results: [String: PhotosMetadataRecord] = [:]

      let query = """
        SELECT a.ZUUID, attr.Z_PK, \(titleSelect), \(captionSelect)
        FROM \(assetTable) a
        LEFT JOIN ZADDITIONALASSETATTRIBUTES attr ON \(joinClause)
        \(descJoinClause)
        WHERE a.ZUUID IS NOT NULL
        """

      for row in try db.prepare(query) {
        guard let rawUUID = row[0] as? String else { continue }
        let uuid = rawUUID.uppercased()
        if !normalizedTargetUUIDs.isEmpty && !normalizedTargetUUIDs.contains(uuid) {
          continue
        }
        let attrPK = row[1] as? Int64
        let title = (row[2] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let caption = (row[3] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let keywords = attrPK.flatMap { keywordMap[$0] } ?? []

        results[uuid] = PhotosMetadataRecord(
          title: (title?.isEmpty == false) ? title : nil,
          caption: (caption?.isEmpty == false) ? caption : nil,
          keywords: keywords.sorted(),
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
