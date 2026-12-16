import AdditionalSourcesCore
import Foundation
import Testing

@testable import RelayReadModel

@Suite("Notes and Voice Memos privacy")
struct NotesAndMemosPrivacyTests {
  private func directory() throws -> URL {
    // SQLite NOFOLLOW also rejects macOS's /var parent symlink.
    let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(
      UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    return root
  }

  @Test("Lock, deletion, trash and encrypted note data exclude even plaintext summaries")
  func notes() async throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("NoteStore.sqlite")
    try ReaderFixture.database(
      url,
      """
      CREATE TABLE ZICCLOUDSYNCINGOBJECT (
        Z_PK INTEGER PRIMARY KEY, ZIDENTIFIER TEXT, ZTITLE1 TEXT, ZTITLE2 TEXT,
        ZSNIPPET TEXT, ZCREATIONDATE3 REAL DEFAULT 1, ZMODIFICATIONDATE1 REAL DEFAULT 2,
        ZFOLDER INTEGER, ZFOLDERTYPE INTEGER DEFAULT 0, ZISPASSWORDPROTECTED INTEGER DEFAULT 0,
        ZMARKEDFORDELETION INTEGER DEFAULT 0, ZTRASHEDDATE REAL
      );
      CREATE TABLE ZICNOTEDATA (Z_PK INTEGER PRIMARY KEY, ZNOTE INTEGER, ZDATA BLOB, ZCRYPTOTAG BLOB);
      INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK,ZTITLE2,ZFOLDERTYPE,ZMARKEDFORDELETION) VALUES
        (1, 'Projects', 0, 0), (2, 'Other language', 1, 0), (3, 'Removed', 0, 1);
      INSERT INTO ZICCLOUDSYNCINGOBJECT
        (Z_PK,ZIDENTIFIER,ZTITLE1,ZSNIPPET,ZFOLDER,ZISPASSWORDPROTECTED,ZMARKEDFORDELETION,ZTRASHEDDATE)
      VALUES
        (4, 'ok', 'Meeting notes', 'Plans', 1, 0, 0, NULL),
        (5, 'locked', 'Secret', 'Private', 1, 1, 0, NULL),
        (6, 'trash', 'Secret', 'Private', 2, 0, 0, NULL),
        (7, 'gone', 'Secret', 'Private', 1, 0, 1, NULL),
        (8, 'ambiguous', 'Secret', 'Private', 1, NULL, 0, NULL),
        (9, 'encrypted', 'Secret', 'Private', 1, 0, 0, NULL),
        (10, 'orphan', 'Secret', 'Private', 99, 0, 0, NULL),
        (11, 'removed-folder', 'Secret', 'Private', 3, 0, 0, NULL),
        (12, 'trash-date', 'Secret', 'Private', 1, 0, 0, 3.5);
      INSERT INTO ZICNOTEDATA (ZNOTE,ZDATA)
        SELECT Z_PK, CAST('Body text' AS BLOB) FROM ZICCLOUDSYNCINGOBJECT WHERE Z_PK >= 4;
      UPDATE ZICNOTEDATA SET ZCRYPTOTAG = X'01' WHERE ZNOTE = 9;
      """)
    let bytes = try Data(contentsOf: url)
    let archive = try AppleNotesSource.readNotesReadOnly(databasePath: url.path)
    #expect(archive.map(\.noteID) == ["ok"])
    let adapter = NotesSourceAdapter(databasePath: url.path)
    let records = try await adapter.listNotes()
    #expect(records.map(\.rawRecordKey) == ["ok"])
    #expect(records.first?.matchesLiteralQuery("Body text") == true)
    #expect(try await adapter.readNote(matching: .exact("locked")) == nil)
    #expect(try Data(contentsOf: url) == bytes)
    try ReaderFixture.database(
      url,
      """
      UPDATE ZICNOTEDATA SET ZDATA = CAST('Verification code 123456' AS BLOB) WHERE ZNOTE = 4;
      UPDATE ZICCLOUDSYNCINGOBJECT SET ZSNIPPET = '1234' WHERE Z_PK = 4;
      """)
    let redacted = try await adapter.readNote(matching: .exact("ok"))
    #expect(redacted?.matchesLiteralQuery("1234") == false)
    #expect(redacted?.payload == .note(text: "", folder: "Projects"))
    try ReaderFixture.database(
      url,
      """
      UPDATE ZICCLOUDSYNCINGOBJECT SET ZISPASSWORDPROTECTED = 1 WHERE Z_PK = 4;
      """)
    #expect(try await adapter.readNote(matching: .exact("ok")) == nil)
    #expect(try await adapter.listNotes().isEmpty)
  }

  @Test("Unknown eligibility never falls back to note titles or unindexed audio files")
  func unsupported() async throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let notes = root.appendingPathComponent("NoteStore.sqlite")
    try ReaderFixture.database(
      notes,
      """
      CREATE TABLE ZICCLOUDSYNCINGOBJECT (Z_PK INTEGER PRIMARY KEY, ZTITLE1 TEXT);
      CREATE TABLE ZICNOTEDATA (Z_PK INTEGER PRIMARY KEY, ZNOTE INTEGER, ZDATA BLOB);
      INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (1, 'Private');
      """)
    #expect(throws: (any Error).self) {
      try AppleNotesSource.readNotesReadOnly(databasePath: notes.path)
    }
    await #expect(throws: ReaderError.unsupported) {
      try await NotesSourceAdapter(databasePath: notes.path).listNotes()
    }
    let memos = VoiceMemosSourceAdapter(recordingsDirectory: root)
    try Data().write(to: root.appendingPathComponent("forgotten.m4a"))
    await #expect(throws: ReaderError.unavailable) { try await memos.listVoiceMemos() }
    try ReaderFixture.database(
      root.appendingPathComponent("CloudRecordings.db"),
      """
      CREATE TABLE ZCLOUDRECORDING(Z_PK INTEGER PRIMARY KEY, ZPATH TEXT, ZDATE REAL, ZDURATION REAL);
      INSERT INTO ZCLOUDRECORDING VALUES (1, 'forgotten.m4a', 1, 2);
      """)
    await #expect(throws: ReaderError.unsupported) { try await memos.listVoiceMemos() }
  }

  @Test("Recording metadata is indexed, bounded and redacted before search and detail")
  func voiceMemos() async throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("CloudRecordings.db")
    try Data().write(to: root.appendingPathComponent("deleted.m4a"))
    try Data().write(to: root.appendingPathComponent("unindexed.m4a"))
    try ReaderFixture.database(
      url,
      """
      CREATE TABLE ZCLOUDRECORDING(Z_PK INTEGER PRIMARY KEY, ZPATH TEXT, ZDATE REAL, ZDURATION REAL,
        ZCUSTOMLABEL TEXT, ZTRANSCRIPTION TEXT, ZDELETIONDATE REAL, ZISLOCKED INTEGER DEFAULT 0);
      INSERT INTO ZCLOUDRECORDING VALUES
        (1,'label.m4a',1,12.345,'Meeting','Verification code 123456',NULL,0),
        (2,'deleted.m4a',2,2,'Removed','Private',4,0),
        (3,'locked.m4a',3,2,'Restricted','Private',NULL,1),
        (4,'../external.m4a',4,2,'Outside','Private',NULL,0),
        (5,'/tmp/other.m4a',5,2,'Outside','Private',NULL,0),
        (6,'invalid.m4a',6,1e99,'Invalid','Private',NULL,0),
        (7,'unknown.m4a',7,2,'Unknown','Private',NULL,NULL),
        (8,'dupe.m4a',8,2,'Duplicate','Private',NULL,0),
        (9,'dupe.m4a',9,2,'Duplicate','Private',NULL,0);
      """)
    let adapter = VoiceMemosSourceAdapter(recordingsDirectory: root)
    let memos = try await adapter.listVoiceMemos()
    #expect(memos.map(\.rawRecordKey) == ["label.m4a"])
    #expect(memos.first?.matchesLiteralQuery("123456") == false)
    let detail = try await adapter.readVoiceMemo(matching: .exact("label.m4a"))
    #expect(detail?.payload == .voiceMemo(durationMs: 12_345, transcript: nil))
    #expect(try await adapter.readVoiceMemo(matching: .exact("deleted.m4a")) == nil)
    #expect(try await adapter.readVoiceMemo(matching: .exact("dupe.m4a")) == nil)
    try ReaderFixture.database(
      url,
      """
      WITH RECURSIVE items(i) AS (SELECT 10 UNION ALL SELECT i+1 FROM items WHERE i<300)
      INSERT INTO ZCLOUDRECORDING(Z_PK,ZPATH,ZDATE,ZDURATION)
      SELECT i,'recording-'||i||'.m4a',i,1 FROM items;
      """)
    let page = try await adapter.listVoiceMemos()
    #expect(page.count == 250)
    #expect(page.first?.rawRecordKey == "recording-300.m4a")
    #expect(try await adapter.readVoiceMemo(matching: .exact("label.m4a")) != nil)
  }
}
