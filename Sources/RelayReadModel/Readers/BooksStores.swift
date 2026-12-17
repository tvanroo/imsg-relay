import Foundation

/// Restrict discovery to the two known Core Data folders. Multiple generations may coexist
/// during migration. Neither the newest filename nor a date on disk identifies the active one.
struct BooksLocations {
  let documents: URL

  func locate(_ name: String) throws -> URL {
    let directory = documents.appendingPathComponent(name, isDirectory: true)
    do {
      for folder in [documents, directory] {
        let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink == false else {
          throw ReaderError.denied
        }
      }
      var failure: Error?
      guard
        let entries = FileManager.default.enumerator(
          at: directory, includingPropertiesForKeys: nil, options: [.skipsSubdirectoryDescendants],
          errorHandler: { _, error in
            failure = error
            return false
          })
      else { throw ReaderError.unavailable }
      var found: URL?
      for (index, entry) in entries.enumerated() {
        guard index < 128 else { throw ReaderError.tooLarge }
        guard let url = entry as? URL, url.pathExtension == "sqlite" else { continue }
        let stem = url.deletingPathExtension().lastPathComponent
        guard stem == name || stem.hasPrefix(name + "-") || stem.hasPrefix(name + "_") else {
          continue
        }
        guard found == nil else { throw ReaderError.unsupported }
        found = url
      }
      if let failure { throw failure }
      guard let found else { throw ReaderError.unavailable }
      return found
    } catch let error as ReaderError {
      throw error
    } catch {
      let code = (error as NSError).code
      if code == NSFileReadNoPermissionError || code == EACCES || code == EPERM {
        throw ReaderError.denied
      }
      throw ReaderError.unavailable
    }
  }
}

struct BooksAsset {
  let pk: Int64
  let id: String
  let resource: String
  let title: String
  let author: String
  let modified: Double

  init?(_ row: ReaderRow, store: String) {
    guard let pk = row.int("Z_PK"), pk > 0,
      let id = row.string("ZASSETID"), !id.isEmpty,
      let title = row.string("ZTITLE"),
      let date = row.double("ZMODIFICATIONDATE"), (0..<4_000_000_000).contains(date)
    else { return nil }
    self.pk = pk
    self.id = id
    // A local row locator enables indexed reads. Validate it against the store and the
    // immutable asset ID before authorizing a row. This value never goes on the wire.
    resource = "\(pk)-" + ReaderPrivacy.key("books", store, id)
    self.title = ReaderPrivacy.clean(title)
    guard !self.title.isEmpty else { return nil }
    author = ReaderPrivacy.clean(row.string("ZAUTHOR") ?? "")
    modified = date
  }
}

struct BooksStore {
  let db: ReadOnlyStore
  let uuid: String
  let visibility: String

  init(_ url: URL, annotations: Bool, deadline: ContinuousClock.Instant) throws {
    let db = try ReadOnlyStore(url, deadline: deadline)
    guard db.userVersion == 0 else { throw ReaderError.unsupported }
    try db.require("Z_METADATA", columns: ["Z_UUID"])
    let stores = try db.rows("SELECT Z_UUID FROM Z_METADATA LIMIT 2")
    guard stores.count == 1, let value = stores.first?.string("Z_UUID"),
      let uuid = UUID(uuidString: value)
    else { throw ReaderError.unsupported }
    self.uuid = uuid.uuidString
    self.db = db
    let table = annotations ? "ZAEANNOTATION" : "ZBKLIBRARYASSET"
    if annotations {
      try db.require(
        table,
        columns: [
          "Z_PK", "ZANNOTATIONASSETID", "ZANNOTATIONUUID", "ZANNOTATIONDELETED", "ZANNOTATIONTYPE",
          "ZANNOTATIONMODIFICATIONDATE", "ZANNOTATIONSELECTEDTEXT", "ZANNOTATIONNOTE",
        ])
    } else {
      try db.require(
        table,
        columns: [
          "Z_PK", "ZASSETID", "ZTITLE", "ZAUTHOR", "ZMODIFICATIONDATE", "ZISLOCKED", "ZISHIDDEN",
        ])
    }
    let primary = try db.rows(
      "SELECT name,type FROM pragma_table_info(?) WHERE pk>0 LIMIT 2", [.text(table)])
    guard primary.count == 1, primary.first?.string("name") == "Z_PK",
      primary.first?.string("type")?.uppercased() == "INTEGER"
    else { throw ReaderError.unsupported }
    let assetID = annotations ? "ZANNOTATIONASSETID" : "ZASSETID"
    guard try db.hasIndex(table, prefix: [assetID]) else { throw ReaderError.unsupported }
    // A deletion can be a separate row. Require the lookup used to reject a
    // conflicting UUID without scanning unrelated annotations on every read.
    if annotations, try !db.hasIndex(table, prefix: ["ZANNOTATIONUUID"]) {
      throw ReaderError.unsupported
    }
    let columns = try db.columns(table)
    let blocked = [
      "ZISLOCKED", "ZISHIDDEN", "ZSERIESISHIDDEN", "ZDELETEDFLAG", "ZDELETED", "ZISDELETED",
      "ZISENCRYPTED", "ZISEPHEMERAL",
      "ZISTRASHED", "ZANNOTATIONDELETED", "ZANNOTATIONLOCKED", "ZANNOTATIONHIDDEN",
      "ZANNOTATIONENCRYPTED", "ZANNOTATIONTRASHED", "ZISPROTECTED", "ZISRESTRICTED",
    ]
    // Deny NULL and unfamiliar protected-state columns instead of assuming they mean false.
    // Dates and enums (for example, ZDELETIONDATE) need their own verified interpretation.
    let protectionMarkers = [
      "LOCK", "HIDDEN", "HIDE", "VISIB", "DELET", "CRYPT", "TRASH", "PROTECT", "RESTRICT",
      "PRIVATE", "SENSITIVE", "EXPIR", "REDACT", "SECUR", "TOMBSTONE", "EPHEMERAL",
    ]
    for column in columns.subtracting(blocked) {
      if protectionMarkers.contains(where: { column.contains($0) }) {
        throw ReaderError.unsupported
      }
    }
    let flags = blocked.filter(columns.contains)
    visibility =
      annotations
      ? flags.map { "\($0) = 0" }.joined(separator: " AND ")
      : Self.assetVisibility(flags, columns: columns)
  }

  private static func assetVisibility(_ flags: [String], columns: Set<String>) -> String {
    let parents = [
      "ZSERIESCONTAINER", "ZLOCALONLYSERIESITEMSPARENT", "ZPURCHASEDANDLOCALPARENT",
      "ZSUPPLEMENTALCONTENTPARENT",
    ].filter(columns.contains)
    let series = ["ZSERIESID", "ZSERIESSTACKIDS"].filter(columns.contains) + parents
    func visible(_ alias: String) -> String {
      flags.map { flag in
        let field = "\(alias).\(flag)"
        // Only a standalone title can lack a series visibility decision.
        // A NULL lock, hidden or temporary flag always withholds the asset.
        if flag == "ZSERIESISHIDDEN", columns.contains("ZSERIESID"),
          columns.contains("ZSERIESCONTAINER")
        {
          let standalone = series.map { "\(alias).\($0) IS NULL" }.joined(separator: " AND ")
          return "(\(field) = 0 OR (\(field) IS NULL AND \(standalone)))"
        }
        return "\(field) = 0"
      }.joined(separator: " AND ")
    }
    // Validate each referenced parent by primary key. Do not follow cycles,
    // broken links or unverified nested relationships through the library.
    let root = parents.map { "parent.\($0) IS NULL" }.joined(separator: " AND ")
    let relationships = parents.map { link in
      """
      (book.\(link) IS NULL OR (book.\(link) > 0 AND EXISTS (
        SELECT 1 FROM ZBKLIBRARYASSET AS parent WHERE parent.Z_PK = book.\(link)
          AND \(visible("parent")) AND \(root)
      )))
      """
    }
    return ([visible("book")] + relationships).joined(separator: " AND ")
  }

  func assets(keys: [Int64] = [], before: Int64? = nil) throws -> (
    books: [BooksAsset], before: Int64?
  ) {
    var arguments = keys.map(ReaderValue.int)
    let filter: String
    if !keys.isEmpty {
      filter = "AND Z_PK IN (\(Array(repeating: "?", count: keys.count).joined(separator: ",")))"
    } else if let before {
      filter = "AND Z_PK < ?"
      arguments = [.int(before)]
    } else {
      filter = ""
    }
    let rows = try db.rows(
      """
      SELECT Z_PK,ZASSETID,ZTITLE,ZAUTHOR,ZMODIFICATIONDATE
      FROM ZBKLIBRARYASSET AS book
      WHERE \(visibility) \(filter) AND Z_PK > 0
        AND typeof(ZMODIFICATIONDATE) IN ('integer','real')
        AND typeof(ZASSETID) = 'text' AND instr(ZASSETID,char(0)) = 0 AND length(CAST(ZASSETID AS BLOB)) BETWEEN 1 AND 1024
        AND length(CAST(ZTITLE AS BLOB)) BETWEEN 1 AND 4096
        AND (ZAUTHOR IS NULL OR length(CAST(ZAUTHOR AS BLOB)) <= 4096)
        AND NOT EXISTS (
          SELECT 1 FROM ZBKLIBRARYASSET AS other
          WHERE other.ZASSETID = book.ZASSETID AND other.Z_PK != book.Z_PK
        )
      ORDER BY Z_PK DESC LIMIT 250
      """, arguments)
    let next = rows.count == 250 ? rows.last?.int("Z_PK") : nil
    return (rows.compactMap { BooksAsset($0, store: uuid) }, next)
  }
}
