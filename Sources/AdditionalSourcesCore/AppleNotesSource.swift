import Foundation
import RelayCore
import SQLite

public struct AppleNoteRecord: Codable, Sendable, Equatable {
  public let noteID: String
  public let title: String
  public let folderName: String?
  public let snippet: String
  public let bodyText: String
  public let createdAt: Date
  public let modifiedAt: Date
}

public actor AppleNotesSource: ManagedPipeline {
  public nonisolated let id = "apple_notes"
  public nonisolated let kind: PipelineKind = .appleNotes
  public nonisolated let displayName = "Apple Notes -> Archive"

  private let noteStoreDatabasePath: String
  private let inventoryStore: SourcesInventoryStore
  private let stagingManager: StagingManager
  private let destination: any ArchiveDestination
  private let secondaryDestinations: [any ArchiveDestination]
  private let onEvent: (@Sendable (PipelineEvent) -> Void)?

  private var state: PipelineState = .idle
  private var lastActivityAt: Date?
  private var lastVerifiedDeliveryAt: Date?
  private var lastError: String?

  public init(
    noteStoreDatabasePath: String = AdditionalSourcesConfig.defaultNotesDatabasePath,
    inventoryStore: SourcesInventoryStore,
    stagingManager: StagingManager,
    destination: any ArchiveDestination,
    secondaryDestinations: [any ArchiveDestination] = [],
    onEvent: (@Sendable (PipelineEvent) -> Void)? = nil
  ) {
    self.noteStoreDatabasePath = noteStoreDatabasePath
    self.inventoryStore = inventoryStore
    self.stagingManager = stagingManager
    self.destination = destination
    self.secondaryDestinations = secondaryDestinations
    self.onEvent = onEvent
  }

  public func start() async {
    state = .running
    _ = try? await syncOnce()
  }

  public func stop() async {
    state = .idle
  }

  public func handleSystemSleep() async {}

  public func handleSystemWake() async {
    _ = try? await syncOnce()
  }

  public func healthSnapshot() async -> PipelineHealthSnapshot {
    let items = (try? inventoryStore.items(sourceKind: kind)) ?? []
    let verifiedCount = items.filter { $0.status == .verified }.count
    let retainedCount = items.filter { $0.status == .sourceDeletedRetained }.count
    return PipelineHealthSnapshot(
      id: id,
      kind: kind,
      displayName: displayName,
      state: state,
      lastActivityAt: lastActivityAt,
      lastVerifiedDeliveryAt: lastVerifiedDeliveryAt,
      pendingCount: 0,
      errorMessage: lastError,
      metrics: [
        "verified": "\(verifiedCount)",
        "retainedDeleted": "\(retainedCount)",
      ]
    )
  }

  public struct SyncResult: Sendable, Equatable {
    public let scanned: Int
    public let revisionsCreated: Int
    public let skippedIdentical: Int
    public let retainedDeleted: Int
  }

  public func syncOnce() async throws -> SyncResult {
    let notes: [AppleNoteRecord]
    do {
      notes = try Self.readNotesReadOnly(databasePath: noteStoreDatabasePath)
    } catch {
      state = .permissionDenied
      lastError = "Unable to read eligible notes. Check Notes access and the local store."
      return SyncResult(scanned: 0, revisionsCreated: 0, skippedIdentical: 0, retainedDeleted: 0)
    }

    _ = try await destination.ensureArchiveIdentity()
    var seenKeys: Set<String> = []
    var created = 0
    var skipped = 0

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601

    for note in notes {
      let itemKey = "apple_note:\(note.noteID)"
      seenKeys.insert(itemKey)

      let markdown = Self.renderMarkdown(note)
      let mdData = Data(markdown.utf8)
      let mdSha = DigestUtils.sha256Hex(data: mdData)
      let metaData = try encoder.encode(note)
      let metaSha = DigestUtils.sha256Hex(data: metaData)
      let fingerprint = DigestUtils.sha256Hex(string: "\(mdSha)|\(metaSha)")

      let existing = try inventoryStore.item(key: itemKey)
      let slug = String(DigestUtils.sha256Hex(string: note.noteID).prefix(10))
      let relDir = existing?.relativeDir ?? Self.relativeDirectory(date: note.createdAt, slug: slug)

      if let existing,
        existing.status == .verified,
        existing.currentFingerprint == fingerprint,
        let latest = try? await destination.readLatestPointer(relativeAssetDir: relDir),
        latest.revisionFingerprint == fingerprint
      {
        skipped += 1
        continue
      }

      let intentID = UUID().uuidString.lowercased()
      let stageDir = try await stagingManager.prepareDirectory(intentID: intentID)
      defer { stagingManager.cleanupDirectory(intentID: intentID) }

      try mdData.write(to: stageDir.appendingPathComponent("note.md"), options: .atomic)
      try metaData.write(
        to: stageDir.appendingPathComponent("note-metadata.json"), options: .atomic)

      let nextRevNum = (existing?.currentRevisionNumber ?? 0) + 1
      let revName = String(format: "rev-%04d_%@", nextRevNum, String(fingerprint.prefix(8)))

      let components = [
        ManifestComponent(
          role: "note_markdown", filename: "note.md",
          byteSize: Int64(mdData.count), sha256: mdSha, uti: "net.daringfireball.markdown"),
        ManifestComponent(
          role: "note_metadata", filename: "note-metadata.json",
          byteSize: Int64(metaData.count), sha256: metaSha),
      ]
      let manifest = ArchiveManifest(
        assetID: itemKey,
        revisionName: revName,
        revisionNumber: nextRevNum,
        revisionFingerprint: fingerprint,
        effectiveCreationDate: note.createdAt,
        mediaType: "note",
        title: note.title,
        albumNames: note.folderName.map { [$0] } ?? [],
        sourceNotice: SourceNotice.text(for: "notes"),
        components: components
      )
      try encoder.encode(manifest).write(
        to: stageDir.appendingPathComponent("manifest.json"), options: .atomic)

      let staged = StagedRevision(
        assetID: itemKey,
        revisionName: revName,
        revisionNumber: nextRevNum,
        fingerprint: fingerprint,
        directoryURL: stageDir,
        filenames: ["note.md", "note-metadata.json", "manifest.json"],
        manifest: manifest
      )

      let outcome = try await destination.publishRevision(
        staged, relativeAssetDir: relDir, intentID: intentID, journal: nil, faultInjector: nil)
      switch outcome {
      case .published, .alreadyPresentIdentical:
        let ts = outcome.verifiedDate ?? Date()
        try inventoryStore.recordVerified(
          itemKey: itemKey,
          sourceKind: kind,
          relativeDir: relDir,
          revisionName: revName,
          revisionNumber: nextRevNum,
          fingerprint: fingerprint,
          updatedAt: ts
        )
        for sec in secondaryDestinations {
          _ = try? await sec.publishRevision(
            staged, relativeAssetDir: relDir, intentID: "sec-\(intentID)",
            journal: nil, faultInjector: nil)
        }
        lastVerifiedDeliveryAt = ts
        created += 1
        onEvent?(
          PipelineEvent(
            pipelineID: id, level: .relayed, summary: "Archived an eligible note.")
        )
      case .conflict:
        try inventoryStore.recordConflict(
          itemKey: itemKey, sourceKind: kind, relativeDir: relDir,
          revisionName: revName, revisionNumber: nextRevNum, fingerprint: fingerprint)
        onEvent?(
          PipelineEvent(pipelineID: id, level: .warning, summary: "Note archive conflict."))
      }
    }

    let retained = try inventoryStore.markMissingRetained(sourceKind: kind, seenKeys: seenKeys)
    state = .running
    lastActivityAt = Date()
    lastError = nil
    return SyncResult(
      scanned: notes.count, revisionsCreated: created, skippedIdentical: skipped,
      retainedDeleted: retained)
  }

}

extension AppleNotesSource {
  // The archive and assistant readers share a single eligibility predicate. In particular,
  // Recently Deleted can still have a title, snippet and plaintext body in the note store.
  package static func eligibleNotesQuery(
    objectColumns objects: Set<String>, dataColumns data: Set<String>
  ) -> String? {
    guard
      objects.isSuperset(of: [
        "Z_PK", "ZIDENTIFIER", "ZTITLE1", "ZTITLE2", "ZFOLDER", "ZFOLDERTYPE",
        "ZMARKEDFORDELETION", "ZISPASSWORDPROTECTED", "ZCREATIONDATE3", "ZMODIFICATIONDATE1",
      ]), data.isSuperset(of: ["Z_PK", "ZNOTE", "ZDATA"])
    else { return nil }

    var filters = [
      "o.ZTITLE1 IS NOT NULL", "o.ZIDENTIFIER IS NOT NULL", "o.ZISPASSWORDPROTECTED = 0",
      "o.ZMARKEDFORDELETION = 0", "f.ZMARKEDFORDELETION = 0", "f.ZFOLDERTYPE = 0",
      "f.ZTITLE1 IS NULL", "COALESCE(f.ZISPASSWORDPROTECTED, 0) = 0",
    ]
    let flags: Set<String> = [
      "ZLOCKED", "ZISLOCKED", "ZISENCRYPTED", "ZISHIDDEN", "ZISPRIVATE", "ZISSENSITIVE",
      "ZDELETED", "ZISDELETED", "ZTRASHED", "ZISTRASHED", "ZISINTRASH", "ZISEXPIRED",
    ]
    let absent: Set<String> = [
      "ZTRASHEDDATE", "ZTRASHDATE", "ZDELETIONDATE", "ZDELETEDDATE", "ZDELETEDATE", "ZDATEDELETED",
      "ZDELETEDAT",
      "ZCRYPTOVERIFIER", "ZCRYPTOINITIALIZATIONVECTOR", "ZCRYPTOTAG", "ZENCRYPTEDVALUESJSON",
      "ZENCRYPTEDDATA", "ZCRYPTOSALT", "ZCRYPTOWRAPPEDKEY", "ZEXPIRATIONDATE",
    ]
    for column in objects.union(data).sorted() {
      if flags.contains(column) || absent.contains(column) {
        let condition = flags.contains(column) ? "= 0" : "IS NULL"
        if objects.contains(column) {
          filters.append("o.\(column) \(condition)")
          if flags.contains(column) {
            filters.append("COALESCE(f.\(column), 0) = 0")
          } else {
            filters.append("f.\(column) IS NULL")
          }
        }
        if data.contains(column) { filters.append("d.\(column) \(condition)") }
      } else if [
        "TRASH", "ENCRYPT", "ISLOCKED", "DELET", "PASSWORDPROTECT", "HIDDEN", "SENSITIVE", "EXPIR",
      ].contains(
        where: { column.contains($0) }
      ), column != "ZISPASSWORDPROTECTED", column != "ZMARKEDFORDELETION" {
        return nil
      }
    }
    for flag in ["ZISPASSWORDPROTECTED", "ZMARKEDFORDELETION"] where data.contains(flag) {
      filters.append("d.\(flag) = 0")
    }
    if objects.contains("ZNOTEDATA") { filters.append("o.ZNOTEDATA = d.Z_PK") }
    let snippet = objects.contains("ZSNIPPET") ? "o.ZSNIPPET" : "NULL"
    return """
      SELECT o.ZIDENTIFIER AS noteID, o.ZTITLE1 AS title, \(snippet) AS snippet,
             o.ZCREATIONDATE3 AS created, o.ZMODIFICATIONDATE1 AS modified,
             f.ZTITLE2 AS folder, d.ZDATA AS body
      FROM ZICCLOUDSYNCINGOBJECT o
      JOIN ZICCLOUDSYNCINGOBJECT f ON f.Z_PK = o.ZFOLDER
      JOIN ZICNOTEDATA d ON d.ZNOTE = o.Z_PK
      WHERE \(filters.joined(separator: " AND "))
      """
  }

  package static func decodeNote(
    id: String?, title: String?, snippet: String?, created: Double?, modified: Double?,
    folder: String?, data: Data?
  ) -> AppleNoteRecord? {
    guard let id, !id.isEmpty, !id.utf8.contains(0), id.utf8.count <= 512, let title,
      let created, let modified, (-63_000_000_000.0...252_000_000_000.0).contains(created),
      (-63_000_000_000.0...252_000_000_000.0).contains(modified)
    else { return nil }
    let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
    return AppleNoteRecord(
      noteID: id, title: title, folderName: folder, snippet: snippet ?? "",
      bodyText: body.isEmpty ? (snippet ?? "") : body,
      createdAt: Date(timeIntervalSinceReferenceDate: created),
      modifiedAt: Date(timeIntervalSinceReferenceDate: modified))
  }

  public static func readNotesReadOnly(databasePath: String) throws -> [AppleNoteRecord] {
    let db = try Connection(databasePath, readonly: true)
    db.busyTimeout = 0.025
    try db.execute(
      "PRAGMA query_only=ON; PRAGMA trusted_schema=OFF; PRAGMA temp_store=MEMORY; BEGIN;")
    func columns(_ table: String) throws -> Set<String> {
      let query = try db.prepare("SELECT name FROM pragma_table_info(?)", table)
      var names: Set<String> = []
      while let row = try query.failableNext(), let name = row[0] as? String {
        names.insert(name.uppercased())
      }
      return names
    }
    guard
      let sql = try eligibleNotesQuery(
        objectColumns: columns("ZICCLOUDSYNCINGOBJECT"), dataColumns: columns("ZICNOTEDATA"))
    else {
      // Never mark the whole inventory as missing when a schema changes.
      throw NSError(domain: "AppleNotesSource", code: 3)
    }
    let query = try db.prepare(sql + " ORDER BY o.Z_PK ASC")
    var records: [AppleNoteRecord] = []
    while let row = try query.failableNext() {
      try Task.checkCancellation()
      if let note = decodeNote(
        id: row[0] as? String, title: row[1] as? String, snippet: row[2] as? String,
        created: row[3] as? Double, modified: row[4] as? Double, folder: row[5] as? String,
        data: (row[6] as? SQLite.Blob).map { Data($0.bytes) })
      {
        records.append(note)
      }
    }
    return records
  }

  private static func renderMarkdown(_ note: AppleNoteRecord) -> String {
    var out: [String] = []
    out.append("# \(note.title)")
    if let folder = note.folderName, !folder.isEmpty {
      out.append("")
      out.append("- Folder: \(folder)")
    }
    let iso = ISO8601DateFormatter()
    out.append("- Created: \(iso.string(from: note.createdAt))")
    out.append("- Modified: \(iso.string(from: note.modifiedAt))")
    out.append("")
    out.append(note.bodyText)
    return out.joined(separator: "\n") + "\n"
  }

  private static func relativeDirectory(date: Date, slug: String) -> String {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
    let c = cal.dateComponents([.year, .month, .day], from: date)
    let y = String(format: "%04d", c.year ?? 1970)
    let m = String(format: "%02d", c.month ?? 1)
    let d = String(format: "%02d", c.day ?? 1)
    return "apple-notes/\(y)/\(m)/\(y)-\(m)-\(d)_\(slug)"
  }
}

extension PublishOutcome {
  fileprivate var verifiedDate: Date? {
    if case .published(_, let date) = self { return date }
    return nil
  }
}
