import Foundation
import IMsgRelayCore
import SQLite
import Testing

@testable import AdditionalSourcesCore
@testable import RelayCore

@Suite("Phase 5 Additional Sources Tests")
struct AdditionalSourcesTests {
  private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("mac-relay-phase5-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func checkArchive(
    _ destination: AtomicFilesystemDestination, record: AdditionalSourceItemRecord, source: String
  ) throws {
    let directory = destination.currentArchiveRootURL().appendingPathComponent(record.relativeDir)
      .appendingPathComponent(record.currentRevisionName)
    let data = try Data(contentsOf: directory.appendingPathComponent("manifest.json"))
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let manifest = try decoder.decode(ArchiveManifest.self, from: data)
    let notice = try #require(SourceNotice.Settings().text(for: source))
    #expect(manifest.sourceNotice == notice)
    #expect(manifest.assetID == record.itemKey)
    #expect(manifest.revisionFingerprint == record.currentFingerprint)
    var digests = [String]()
    for component in manifest.components {
      let bytes = try Data(contentsOf: directory.appendingPathComponent(component.filename))
      #expect(bytes.range(of: Data(notice.utf8)) == nil)
      #expect(component.sha256 == DigestUtils.sha256Hex(data: bytes))
      digests.append(component.sha256)
    }
    #expect(
      DigestUtils.sha256Hex(string: digests.joined(separator: "|")) == record.currentFingerprint)
  }

  @Test("VoiceMemosSource archives recordings + metadata idempotently and retains deleted memos")
  func voiceMemosArchiveAndRetention() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let recordingsDir = temp.appendingPathComponent("Recordings")
    let archiveRoot = temp.appendingPathComponent("Archive")
    try FileManager.default.createDirectory(at: recordingsDir, withIntermediateDirectories: true)

    let memoURL = recordingsDir.appendingPathComponent("memo-001.m4a")
    try Data("M4A-AUDIO-SAMPLE".utf8).write(to: memoURL)

    // Create optional CloudRecordings.db title
    let db = try Connection(recordingsDir.appendingPathComponent("CloudRecordings.db").path)
    try db.execute(
      """
      CREATE TABLE ZCLOUDRECORDING (Z_PK INTEGER PRIMARY KEY, ZPATH TEXT, ZCUSTOMLABEL TEXT, ZDATE REAL, ZDURATION REAL);
      INSERT INTO ZCLOUDRECORDING VALUES (1, 'memo-001.m4a', 'Architecture Brainstorm', 750000000.0, 42.5);
      """)

    let store = try SourcesInventoryStore(path: ":memory:")
    let staging = StagingManager(
      rootURL: temp.appendingPathComponent("Staging"),
      minFreeBytes: 1_000_000,
      maxUsageBytes: 100_000_000,
      freeBytesProvider: { _ in 50_000_000_000 }
    )
    let dest = AtomicFilesystemDestination(id: "nas", name: "NAS", rootURL: archiveRoot)

    let source = VoiceMemosSource(
      recordingsDirectory: recordingsDir,
      inventoryStore: store,
      stagingManager: staging,
      destination: dest
    )

    let first = try await SourceNotice.$settingsFile.withValue(
      temp.appendingPathComponent("settings.json")
    ) {
      try await source.syncOnce()
    }
    #expect(first.scanned == 1)
    #expect(first.revisionsCreated == 1)
    #expect(first.retainedDeleted == 0)

    // Idempotent second run
    let second = try await source.syncOnce()
    #expect(second.revisionsCreated == 0)
    #expect(second.skippedIdentical == 1)

    // Delete source memo -> retained in archive
    try FileManager.default.removeItem(at: memoURL)
    let third = try await source.syncOnce()
    #expect(third.retainedDeleted == 1)
    let rec = try #require(try store.item(key: "voice_memo:memo-001.m4a"))
    #expect(rec.status == .sourceDeletedRetained)
    try checkArchive(dest, record: rec, source: "voice_memos")
    let ver = try await dest.verifyRevision(
      relativeAssetDir: rec.relativeDir, revisionName: rec.currentRevisionName)
    #expect(ver.verified == true)
  }

  @Test(
    "AppleNotesSource reads NoteStore.sqlite read-only, exports Markdown, deduplicates, and versions edits"
  )
  func appleNotesExtractionAndVersioning() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let notesDBURL = temp.appendingPathComponent("NoteStore.sqlite")
    let db = try Connection(notesDBURL.path)
    try db.execute(
      """
      CREATE TABLE ZICCLOUDSYNCINGOBJECT (
        Z_PK INTEGER PRIMARY KEY,
        ZIDENTIFIER TEXT,
        ZTITLE1 TEXT,
        ZTITLE2 TEXT,
        ZSNIPPET TEXT,
        ZCREATIONDATE3 REAL,
        ZMODIFICATIONDATE1 REAL,
        ZFOLDER INTEGER, ZFOLDERTYPE INTEGER DEFAULT 0,
        ZISPASSWORDPROTECTED INTEGER DEFAULT 0, ZMARKEDFORDELETION INTEGER DEFAULT 0
      );
      CREATE TABLE ZICNOTEDATA (Z_PK INTEGER PRIMARY KEY, ZNOTE INTEGER, ZDATA BLOB);

      INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK, ZTITLE2) VALUES (1, 'Projects');
      INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK, ZIDENTIFIER, ZTITLE1, ZSNIPPET, ZCREATIONDATE3, ZMODIFICATIONDATE1, ZFOLDER)
        VALUES (2, 'note-uuid-1', 'Design Notes', 'Line 1 summary', 750000000.0, 750000100.0, 1);
      INSERT INTO ZICNOTEDATA VALUES (1, 2, X'48656c6c6f204d61726b646f776e');
      """)

    let store = try SourcesInventoryStore(path: ":memory:")
    let staging = StagingManager(
      rootURL: temp.appendingPathComponent("Staging"),
      minFreeBytes: 1_000_000,
      maxUsageBytes: 100_000_000,
      freeBytesProvider: { _ in 50_000_000_000 }
    )
    let dest = AtomicFilesystemDestination(
      id: "nas", name: "NAS", rootURL: temp.appendingPathComponent("Archive"))

    let source = AppleNotesSource(
      noteStoreDatabasePath: notesDBURL.path,
      inventoryStore: store,
      stagingManager: staging,
      destination: dest
    )

    let r1 = try await SourceNotice.$settingsFile.withValue(
      temp.appendingPathComponent("settings.json")
    ) {
      try await source.syncOnce()
    }
    #expect(r1.scanned == 1)
    #expect(r1.revisionsCreated == 1)

    let r2 = try await source.syncOnce()
    #expect(r2.revisionsCreated == 0)
    #expect(r2.skippedIdentical == 1)

    // Edit note body in SQLite -> creates rev-0002_*
    try db.run(
      "UPDATE ZICNOTEDATA SET ZDATA = ? WHERE ZNOTE = 2",
      SQLite.Blob(bytes: Array("Updated body text".utf8)))
    let r3 = try await SourceNotice.$settingsFile.withValue(
      temp.appendingPathComponent("settings.json")
    ) {
      try await source.syncOnce()
    }
    #expect(r3.revisionsCreated == 1)
    let rec = try #require(try store.item(key: "apple_note:note-uuid-1"))
    #expect(rec.currentRevisionNumber == 2)
    try checkArchive(dest, record: rec, source: "notes")
  }

  @Test(
    "ContactsSnapshotSource exports vCard + JSON snapshot and deduplicates unchanged address book")
  func contactsSnapshotVersioning() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let contacts = [
      AppleContactRecord(
        identifier: "c-1", fullName: "Alex Rivera",
        phones: ["+15550100100"], emails: ["alex@example.com"])
    ]
    let provider = InMemoryContactsSnapshotProvider(granted: true, records: contacts)
    let store = try SourcesInventoryStore(path: ":memory:")
    let staging = StagingManager(
      rootURL: temp.appendingPathComponent("Staging"),
      minFreeBytes: 1_000_000,
      maxUsageBytes: 100_000_000,
      freeBytesProvider: { _ in 50_000_000_000 }
    )
    let dest = AtomicFilesystemDestination(
      id: "nas", name: "NAS", rootURL: temp.appendingPathComponent("Archive"))

    let mirror = AtomicFilesystemDestination(
      id: "mirror", name: "Mirror", rootURL: temp.appendingPathComponent("Mirror"))
    let source = ContactsSnapshotSource(
      provider: provider,
      inventoryStore: store,
      stagingManager: staging,
      destination: dest,
      secondaryDestinations: [mirror]
    )

    let s1 = try await SourceNotice.$settingsFile.withValue(
      temp.appendingPathComponent("settings.json")
    ) {
      try await source.snapshotNow()
    }
    #expect(s1.contactCount == 1)
    #expect(s1.createdNewRevision == true)

    let s2 = try await source.snapshotNow()
    #expect(s2.createdNewRevision == false)
    #expect(s2.revisionName == s1.revisionName)
    let record = try #require(try store.item(key: "contacts_snapshot:latest"))
    try checkArchive(dest, record: record, source: "contacts")
    try checkArchive(mirror, record: record, source: "contacts")
  }
}
