import Foundation
import Testing

@testable import RelayReadModel

@Suite("Notes response scope")
struct NotesResponseTests {
  private func makeStore() throws -> URL {
    let db = URL(fileURLWithPath: "/private/tmp")
      .appendingPathComponent("synthetic-note-\(UUID().uuidString).sqlite")
    try ReaderFixture.database(
      db,
      """
      CREATE TABLE ZICCLOUDSYNCINGOBJECT(
        Z_PK INTEGER PRIMARY KEY, ZTITLE1 TEXT, ZTITLE2 TEXT, ZSNIPPET TEXT, ZIDENTIFIER TEXT,
        ZCREATIONDATE3 REAL DEFAULT 1, ZMODIFICATIONDATE1 REAL DEFAULT 2, ZFOLDER INTEGER,
        ZFOLDERTYPE INTEGER DEFAULT 0, ZMARKEDFORDELETION INTEGER DEFAULT 0,
        ZISPASSWORDPROTECTED INTEGER DEFAULT 0, ZISLOCKED INTEGER DEFAULT 0
      );
      CREATE INDEX lookup ON ZICCLOUDSYNCINGOBJECT(ZIDENTIFIER);
      CREATE TABLE ZICNOTEDATA(Z_PK INTEGER PRIMARY KEY, ZNOTE INTEGER, ZDATA BLOB, ZCRYPTOTAG BLOB);
      CREATE INDEX content ON ZICNOTEDATA(ZNOTE);
      INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK,ZTITLE2) VALUES(1,'Garden');
      INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK,ZTITLE1,ZIDENTIFIER,ZFOLDER,ZSNIPPET)
        VALUES(2,'Planting','seed',1,'Lilacs'),(3,'Harvest','fruit',1,'Pears');
      INSERT INTO ZICNOTEDATA(Z_PK,ZNOTE,ZDATA) VALUES
        (1,2,CAST('Lilacs by the wall' AS BLOB)),(2,3,CAST('Pears in the yard' AS BLOB));
      """)
    return db
  }

  @Test(arguments: [
    "UPDATE ZICCLOUDSYNCINGOBJECT SET ZISPASSWORDPROTECTED=1 WHERE Z_PK=2",
    "UPDATE ZICCLOUDSYNCINGOBJECT SET ZISLOCKED=1 WHERE Z_PK=1",
    "UPDATE ZICCLOUDSYNCINGOBJECT SET ZMARKEDFORDELETION=1 WHERE Z_PK=2",
    "UPDATE ZICCLOUDSYNCINGOBJECT SET ZFOLDERTYPE=1 WHERE Z_PK=1",
    "UPDATE ZICCLOUDSYNCINGOBJECT SET ZTITLE1='Planting plans' WHERE Z_PK=2",
    "UPDATE ZICNOTEDATA SET ZCRYPTOTAG=X'01' WHERE ZNOTE=2",
    "UPDATE ZICNOTEDATA SET ZDATA=CAST('Updated text' AS BLOB) WHERE ZNOTE=2",
    "UPDATE ZICNOTEDATA SET Z_PK=9 WHERE ZNOTE=2",
    "DELETE FROM ZICNOTEDATA WHERE ZNOTE=2",
  ])
  func changesInvalidateQueuedReply(_ update: String) async throws {
    let db = try makeStore()
    defer { try? FileManager.default.removeItem(at: db) }
    let reader = NotesSourceAdapter(databasePath: db.path)
    let seed = try #require(try await reader.readNote(matching: .exact("seed")))
    #expect(seed.matchesLiteralQuery("Lilacs by the wall"))
    try await reader.verify([seed])
    try ReaderFixture.database(db, update)
    await #expect(throws: MCPErrorPayload.itemUnavailable()) {
      try await reader.verify([seed])
    }
  }

  @Test func otherNotesDoNotInvalidateOrDisplaceAReply() async throws {
    let db = try makeStore()
    defer { try? FileManager.default.removeItem(at: db) }
    let reader = NotesSourceAdapter(databasePath: db.path)
    let seed = try #require(try await reader.readNote(matching: .exact("seed")))
    try ReaderFixture.database(
      db,
      """
      WITH RECURSIVE n(i) AS (VALUES(4) UNION ALL SELECT i+1 FROM n WHERE i<260)
      INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK,ZTITLE1,ZIDENTIFIER,ZFOLDER)
        SELECT i, 'Plant', 'id-'||i, 1 FROM n;
      INSERT INTO ZICNOTEDATA(ZNOTE,ZDATA)
        SELECT Z_PK, X'41' FROM ZICCLOUDSYNCINGOBJECT WHERE Z_PK>=4;
      UPDATE ZICNOTEDATA SET ZDATA=zeroblob(3000000) WHERE ZNOTE=3;
      """)
    let recent = try await reader.listNotes()
    #expect(recent.count == 250)
    #expect(!recent.contains(seed))
    try await reader.verify([seed])
    try ReaderFixture.database(
      db, "UPDATE ZICCLOUDSYNCINGOBJECT SET ZIDENTIFIER='seed' WHERE Z_PK=260")
    #expect(try await reader.readNote(matching: .exact("seed")) == nil)
    let updated = try await reader.listNotes()
    #expect(!updated.contains { $0.rawRecordKey == "seed" })
  }

  @Test func protectedDuplicatesCannotResolveToPlaintext() async throws {
    let db = try makeStore()
    defer { try? FileManager.default.removeItem(at: db) }
    let reader = NotesSourceAdapter(databasePath: db.path)
    try ReaderFixture.database(
      db,
      """
      INSERT INTO ZICNOTEDATA(ZNOTE,ZDATA,ZCRYPTOTAG) VALUES(2,X'42',X'01');
      INSERT INTO ZICCLOUDSYNCINGOBJECT(ZTITLE1,ZIDENTIFIER,ZFOLDER,ZISLOCKED)
        VALUES('Private','fruit',1,1);
      """)
    #expect(try await reader.listNotes().isEmpty)
    #expect(try await reader.readNote(matching: .exact("seed")) == nil)
    #expect(try await reader.readNote(matching: .exact("fruit")) == nil)
  }

  @Test func suppressPrivateMetadataAndOversizedRows() async throws {
    let db = try makeStore()
    defer { try? FileManager.default.removeItem(at: db) }
    try ReaderFixture.database(
      db,
      """
      UPDATE ZICCLOUDSYNCINGOBJECT SET ZTITLE1='file:///Users/Hidden/tokens' WHERE Z_PK=2;
      UPDATE ZICCLOUDSYNCINGOBJECT SET ZTITLE2='%252FUsers%252FHidden' WHERE Z_PK=1;
      UPDATE ZICNOTEDATA SET ZDATA=CAST('file:///Users/Hidden/Garden' AS BLOB) WHERE ZNOTE=2;
      UPDATE ZICNOTEDATA SET ZDATA=zeroblob(3000000) WHERE ZNOTE=3;
      """)
    let reader = NotesSourceAdapter(databasePath: db.path)
    let notes = try await reader.listNotes()
    #expect(notes.count == 1)
    let note = try #require(notes.first)
    #expect(!note.matchesLiteralQuery("Hidden"))
    #expect(note.payload == .note(text: "", folder: ""))
    #expect(note.title == "Untitled Note")
    #expect(note.snippet.isEmpty)
  }

  @Test func missingOrReplacedStoreCannotValidate() async throws {
    let db = try makeStore()
    defer { try? FileManager.default.removeItem(at: db) }
    let reader = NotesSourceAdapter(databasePath: db.path)
    let records = try await reader.listNotes()
    #expect(records.count == 2)
    let moved = db.appendingPathExtension("moved")
    try FileManager.default.moveItem(at: db, to: moved)
    defer { try? FileManager.default.removeItem(at: moved) }
    await #expect(throws: MCPErrorPayload.itemUnavailable()) { try await reader.verify(records) }
    try FileManager.default.copyItem(at: moved, to: db)
    await #expect(throws: MCPErrorPayload.itemUnavailable()) { try await reader.verify(records) }
  }

  @Test func expiredBudgetStopsBeforeOpeningStore() async {
    let reader = NotesSourceAdapter(databasePath: "/private/tmp/\(UUID().uuidString)")
    await #expect(throws: ReaderError.busy) {
      try await MCPReadBudget.$deadline.withValue(.now) { try await reader.listNotes() }
    }
  }
}
