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
      lastError = "Unable to read NoteStore.sqlite: \(error.localizedDescription)"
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
            pipelineID: id, level: .relayed, summary: "Archived note '\(note.title)' -> \(revName)")
        )
      case .conflict(_, let reason):
        try inventoryStore.recordConflict(
          itemKey: itemKey, sourceKind: kind, relativeDir: relDir,
          revisionName: revName, revisionNumber: nextRevNum, fingerprint: fingerprint)
        onEvent?(
          PipelineEvent(pipelineID: id, level: .warning, summary: "Note conflict: \(reason)"))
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

  public static func readNotesReadOnly(databasePath: String) throws -> [AppleNoteRecord] {
    guard FileManager.default.fileExists(atPath: databasePath) else {
      throw NSError(
        domain: "AppleNotesSource", code: 2,
        userInfo: [NSLocalizedDescriptionKey: "NoteStore.sqlite not found at \(databasePath)"])
    }
    let db = try Connection(databasePath, readonly: true)
    db.busyTimeout = 3
    try db.execute("PRAGMA query_only = ON;")

    var objectCols: Set<String> = []
    for row in try db.prepare("PRAGMA table_info(ZICCLOUDSYNCINGOBJECT)") {
      if let col = row[1] as? String {
        objectCols.insert(col)
      }
    }
    guard objectCols.contains("ZTITLE1") else { return [] }

    var dataCols: Set<String> = []
    for row in try db.prepare("PRAGMA table_info(ZICNOTEDATA)") {
      if let col = row[1] as? String {
        dataCols.insert(col)
      }
    }

    // Load folder names keyed by Z_PK
    var folderNames: [Int64: String] = [:]
    if objectCols.contains("ZTITLE2") {
      for row in try db.prepare(
        "SELECT Z_PK, ZTITLE2 FROM ZICCLOUDSYNCINGOBJECT WHERE ZTITLE2 IS NOT NULL")
      {
        if let pk = row[0] as? Int64, let fname = row[1] as? String {
          folderNames[pk] = fname
        }
      }
    }

    let idSelect = objectCols.contains("ZIDENTIFIER") ? "o.ZIDENTIFIER" : "CAST(o.Z_PK AS TEXT)"
    let snippetSelect = objectCols.contains("ZSNIPPET") ? "o.ZSNIPPET" : "''"
    let createdSelect = objectCols.contains("ZCREATIONDATE3") ? "o.ZCREATIONDATE3" : "0.0"
    let modSelect = objectCols.contains("ZMODIFICATIONDATE1") ? "o.ZMODIFICATIONDATE1" : "0.0"
    let folderSelect = objectCols.contains("ZFOLDER") ? "o.ZFOLDER" : "NULL"
    let deletedFilter =
      objectCols.contains("ZMARKEDFORDELETION")
      ? "AND (o.ZMARKEDFORDELETION IS NULL OR o.ZMARKEDFORDELETION = 0)"
      : ""

    let hasNoteDataJoin = dataCols.contains("ZNOTE") && dataCols.contains("ZDATA")
    let dataSelect = hasNoteDataJoin ? "d.ZDATA" : "NULL"
    let dataJoin = hasNoteDataJoin ? "LEFT JOIN ZICNOTEDATA d ON d.ZNOTE = o.Z_PK" : ""

    let sql = """
      SELECT \(idSelect), o.ZTITLE1, \(snippetSelect), \(createdSelect), \(modSelect), \(folderSelect), \(dataSelect)
      FROM ZICCLOUDSYNCINGOBJECT o
      \(dataJoin)
      WHERE o.ZTITLE1 IS NOT NULL \(deletedFilter)
      ORDER BY o.Z_PK ASC
      """

    var records: [AppleNoteRecord] = []
    for row in try db.prepare(sql) {
      let noteID = (row[0] as? String) ?? UUID().uuidString
      let title = (row[1] as? String) ?? "Untitled Note"
      let snippet = (row[2] as? String) ?? ""
      let createdSec = (row[3] as? Double) ?? 0
      let modSec = (row[4] as? Double) ?? createdSec
      let folderPK = row[5] as? Int64
      let blob = row[6] as? SQLite.Blob

      let bodyText: String
      if let blob {
        let data = Data(blob.bytes)
        if let utf8 = String(data: data, encoding: .utf8), !utf8.isEmpty {
          bodyText = utf8
        } else {
          bodyText = snippet
        }
      } else {
        bodyText = snippet
      }

      records.append(
        AppleNoteRecord(
          noteID: noteID,
          title: title,
          folderName: folderPK.flatMap { folderNames[$0] },
          snippet: snippet,
          bodyText: bodyText.isEmpty ? snippet : bodyText,
          createdAt: Date(timeIntervalSinceReferenceDate: createdSec),
          modifiedAt: Date(timeIntervalSinceReferenceDate: modSec)
        )
      )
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
