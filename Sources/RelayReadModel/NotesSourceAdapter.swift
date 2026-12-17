import AdditionalSourcesCore
import Foundation
import RelayCore

public enum NotesProjectionHelper {
  public static func normalize(note: AppleNoteRecord) -> NormalizedSourceRecord {
    let timestamp = note.modifiedAt.timeIntervalSince1970 > 0 ? note.modifiedAt : note.createdAt
    let title = ImmichAssetPrivacy.text(note.title) ?? "Untitled Note"
    let folder = ImmichAssetPrivacy.text(note.folderName) ?? ""
    let body = safeBody(note.bodyText)
    // A snippet can be a shortened copy of a suppressed body.
    let snippetSource =
      body.isEmpty && !note.bodyText.isEmpty ? "" : (ImmichAssetPrivacy.text(note.snippet) ?? body)
    return NormalizedSourceRecord(
      source: .notes,
      rawRecordKey: note.noteID,
      timestamp: timestamp,
      title: title,
      snippet: snippetSource,
      hasPreview: false,
      searchableFields: [title, folder, body],
      payload: .note(text: body, folder: folder)
    )
  }

  // Keep ordinary prose and public web links. A local path must not become
  // searchable through either the note text or the fallback to its summary.
  private static let localPath = try? NSRegularExpression(
    pattern:
      #"\b(?:file|smb|afp|obsidian):|(?:^|[\s~("'=])/[^/\s]|/(?:Users|Volumes|private|Library)/"#
      + #"|[\\∕⁄]|%(?:25)*(?:2f|5c)|&(?:sol|bsol|#0*(?:47|92)|#x0*(?:2f|5c));"#,
    options: .caseInsensitive)

  private static func safeBody(_ raw: String) -> String {
    let value = ReaderPrivacy.clean(raw)
    guard !value.isEmpty, let localPath,
      localPath.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) == nil
    else { return "" }
    return value
  }
}

public final class NotesSourceAdapter: NotesSourceReading, Sendable {
  private let database: URL

  public init(databasePath: String = AdditionalSourcesConfig.defaultNotesDatabasePath) {
    self.database = URL(fileURLWithPath: NSString(string: databasePath).expandingTildeInPath)
  }

  public func listNotes() async throws -> [NormalizedSourceRecord] {
    try records().sorted(by: NormalizedSourceRecord.newestFirstOrder)
  }

  public func readNote(matching keyMatch: MCPRecordKeyMatch) async throws -> NormalizedSourceRecord?
  {
    if case .exact(let id) = keyMatch {
      guard validID(id) else { return nil }
      return try records(ids: [id]).first
    }
    let matches = try records().filter { keyMatch.matches($0.rawRecordKey) }
    return matches.count == 1 ? matches.first : nil
  }

  /// Refresh the emitted notes by identity, even if newer notes have pushed them off
  /// the recent page. A change to another note should not invalidate this response.
  func verify(_ records: [NormalizedSourceRecord]) async throws {
    guard !records.isEmpty else { return }
    let ids = Set(records.map(\.rawRecordKey))
    guard ids.count <= 250, ids.allSatisfy(validID) else { throw MCPErrorPayload.itemUnavailable() }
    let fresh: [NormalizedSourceRecord]
    do {
      fresh = try self.records(ids: Array(ids))
    } catch ReaderError.unavailable {
      throw MCPErrorPayload.itemUnavailable()
    }
    guard fresh.count == ids.count,
      records.allSatisfy({ fresh.contains($0) })
    else { throw MCPErrorPayload.itemUnavailable() }
  }

  private func validID(_ id: String) -> Bool {
    !id.isEmpty && id.utf8.count <= 512 && !id.utf8.contains(0)
  }

  private func records(ids: [String]? = nil) throws -> [NormalizedSourceRecord] {
    let deadline = MCPReadBudget.cutoff
    try check(deadline)
    let file = try ReaderPrivacy.regularFile(database)
    let db = try ReadOnlyStore(database, deadline: deadline)
    let objects = try db.columns("ZICCLOUDSYNCINGOBJECT")
    let data = try db.columns("ZICNOTEDATA")
    // A nonunique object key can join a visible note to another row's private body.
    for table in ["ZICCLOUDSYNCINGOBJECT", "ZICNOTEDATA"] {
      let keys = try db.rows(
        "SELECT name,type FROM pragma_table_info(?) WHERE pk>0 LIMIT 2", [.text(table)])
      guard keys.count == 1, keys.first?.string("name")?.uppercased() == "Z_PK",
        keys.first?.string("type")?.uppercased() == "INTEGER"
      else { throw ReaderError.unsupported }
    }
    guard var sql = AppleNotesSource.eligibleNotesQuery(objectColumns: objects, dataColumns: data)
    else { throw ReaderError.unsupported }

    // Reject oversized fields before copying rows out of SQLite. Bound the combined
    // result below the read store's 16 MiB limit for a full 250-note page.
    sql += """
       AND typeof(o.ZIDENTIFIER)='text' AND length(CAST(o.ZIDENTIFIER AS BLOB)) BETWEEN 1 AND 512
       AND typeof(o.ZTITLE1)='text' AND length(CAST(o.ZTITLE1 AS BLOB)) <= 4096
       AND (f.ZTITLE2 IS NULL OR (typeof(f.ZTITLE2)='text' AND length(CAST(f.ZTITLE2 AS BLOB)) <= 4096))
       AND (d.ZDATA IS NULL OR (typeof(d.ZDATA)='blob' AND length(d.ZDATA) <= 49152))
      """
    if objects.contains("ZSNIPPET") {
      sql +=
        " AND (o.ZSNIPPET IS NULL OR (typeof(o.ZSNIPPET)='text' AND length(CAST(o.ZSNIPPET AS BLOB)) <= 4096))"
    }
    if let ids {
      sql += " AND o.ZIDENTIFIER COLLATE BINARY IN (\(placeholders(ids)))"
    }
    sql += " ORDER BY o.ZMODIFICATIONDATE1 DESC, o.Z_PK DESC LIMIT 250"
    let rows = try db.rows(sql, (ids ?? []).map(ReaderValue.text))
    let keys = rows.compactMap { $0.string("noteID") }.filter(validID)
    let identities = try uniqueIdentities(db, ids: keys)
    var records: [NormalizedSourceRecord] = []
    for row in rows {
      try check(deadline)
      guard let id = row.string("noteID"), let identity = identities[Data(id.utf8)],
        let note = AppleNotesSource.decodeNote(
          id: id, title: row.string("title"), snippet: row.string("snippet"),
          created: row.double("created"), modified: row.double("modified"),
          folder: row.string("folder"), data: row.data("body"))
      else { continue }
      var record = NotesProjectionHelper.normalize(note: note)
      record.noteVersion = ReaderPrivacy.key(
        String(file.st_dev), String(file.st_ino), id, identity,
        String(note.createdAt.timeIntervalSinceReferenceDate),
        DigestUtils.sha256Hex(data: row.data("body") ?? Data()))
      records.append(record)
    }
    let after = try ReaderPrivacy.regularFile(database)
    guard after.st_dev == file.st_dev, after.st_ino == file.st_ino else { throw ReaderError.busy }
    try check(deadline)
    return uniqueRecords(records)
  }

  private func check(_ deadline: ContinuousClock.Instant) throws {
    try Task.checkCancellation()
    guard ContinuousClock.now < deadline else { throw ReaderError.busy }
  }

  private func placeholders(_ ids: [String]) -> String {
    Array(repeating: "?", count: ids.count).joined(separator: ",")
  }

  /// Count the candidate identifiers in the same read transaction without filtering
  /// duplicates by eligibility or page position. Do not load any additional bodies.
  private func uniqueIdentities(_ db: ReadOnlyStore, ids: [String]) throws -> [Data: String] {
    guard !ids.isEmpty else { return [:] }
    let rows = try db.rows(
      """
      SELECT o.ZIDENTIFIER AS noteID, o.Z_PK AS objectID, o.ZFOLDER AS folderID, d.Z_PK AS dataID
      FROM ZICCLOUDSYNCINGOBJECT o LEFT JOIN ZICNOTEDATA d ON d.ZNOTE = o.Z_PK
      WHERE o.ZIDENTIFIER COLLATE BINARY IN (\(placeholders(ids)))
      GROUP BY o.ZIDENTIFIER COLLATE BINARY HAVING COUNT(*) = 1
      """, ids.map(ReaderValue.text))
    var identities: [Data: String] = [:]
    for row in rows {
      guard let id = row.string("noteID"),
        let object = row.int("objectID"), let folder = row.int("folderID"),
        let content = row.int("dataID"), object > 0, folder > 0, content > 0
      else { continue }
      identities[Data(id.utf8)] = "\(object)/\(folder)/\(content)"
    }
    return identities
  }
}
