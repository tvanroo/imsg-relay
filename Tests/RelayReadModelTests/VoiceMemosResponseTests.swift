import Foundation
import Testing

@testable import RelayReadModel

@Suite("Voice Memos response scope")
struct VoiceMemosResponseTests {
  private func library() throws -> URL {
    let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    let url = root.appendingPathComponent("CloudRecordings.db")
    try ReaderFixture.database(
      url,
      """
      CREATE TABLE ZCLOUDRECORDING (
        Z_PK INTEGER PRIMARY KEY, ZPATH TEXT, ZDATE REAL DEFAULT 700000000,
        ZDURATION REAL DEFAULT 5, ZCUSTOMLABEL TEXT, ZTRANSCRIPT BLOB,
        ZDELETIONDATE REAL, ZISLOCKED INTEGER DEFAULT 0, ZISPRIVATE INTEGER DEFAULT 0,
        ZUNIQUEID TEXT, ZMARKEDFORDELETION INTEGER DEFAULT 0);
      INSERT INTO ZCLOUDRECORDING (Z_PK, ZPATH, ZCUSTOMLABEL, ZTRANSCRIPT, ZUNIQUEID)
      VALUES (1, 'one.m4a', 'First memo', CAST('Project orchid' AS BLOB), 'original'),
             (2, 'two.m4a', 'Second memo', 'Project olive', 'other');
      """)
    return url
  }

  @Test(arguments: [
    "UPDATE ZCLOUDRECORDING SET ZISPRIVATE = 1 WHERE Z_PK = 1",
    "UPDATE ZCLOUDRECORDING SET ZISLOCKED = 1 WHERE Z_PK = 1",
    "UPDATE ZCLOUDRECORDING SET ZISLOCKED = NULL WHERE Z_PK = 1",
    "UPDATE ZCLOUDRECORDING SET ZDELETIONDATE = 0 WHERE Z_PK = 1",
    "UPDATE ZCLOUDRECORDING SET ZMARKEDFORDELETION = 1 WHERE Z_PK = 1",
    "UPDATE ZCLOUDRECORDING SET Z_PK = 11 WHERE Z_PK = 1",
    "UPDATE ZCLOUDRECORDING SET ZUNIQUEID = 'replacement' WHERE Z_PK = 1",
    "UPDATE ZCLOUDRECORDING SET ZTRANSCRIPT = 'Edited' WHERE Z_PK = 1",
    "UPDATE ZCLOUDRECORDING SET ZCUSTOMLABEL = 'Updated' WHERE Z_PK = 1",
    "UPDATE ZCLOUDRECORDING SET ZPATH = 'one.m4a' WHERE Z_PK = 2",
    "DELETE FROM ZCLOUDRECORDING WHERE Z_PK = 1",
  ])
  func changedBeforeReturn(_ mutation: String) async throws {
    let url = try library()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let adapter = VoiceMemosSourceAdapter(recordingsDirectory: url.deletingLastPathComponent())
    let memo = try #require(try await adapter.readVoiceMemo(matching: .exact("one.m4a")))
    #expect(memo.matchesLiteralQuery("orchid"))
    try await adapter.verify([memo])
    try ReaderFixture.database(url, mutation)
    await #expect(throws: MCPErrorPayload.itemUnavailable()) { try await adapter.verify([memo]) }
  }

  @Test func unrelatedChangesDoNotInvalidateOrReopenAudio() async throws {
    let url = try library()
    let root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let adapter = VoiceMemosSourceAdapter(recordingsDirectory: root)
    let records = try await adapter.listVoiceMemos()
    let one = try #require(records.first { $0.rawRecordKey == "one.m4a" })
    try ReaderFixture.database(
      url,
      """
      UPDATE ZCLOUDRECORDING SET ZTRANSCRIPT = X'FFFF' WHERE Z_PK = 2;
      WITH RECURSIVE items(i) AS (SELECT 3 UNION ALL SELECT i+1 FROM items WHERE i<350)
      INSERT INTO ZCLOUDRECORDING(Z_PK,ZPATH,ZDATE)
      SELECT i,'recording-'||i||'.m4a',700000000+i FROM items;
      """)
    try await adapter.verify([one])
    #expect(try await adapter.readVoiceMemo(matching: .exact("one.m4a")) == one)
    #expect(try await adapter.listVoiceMemos().count == 250)
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: root.path) == ["CloudRecordings.db"])
  }

  @Test func duplicateOutsidePageAndProtectedAliasCannotResolve() async throws {
    let url = try library()
    let root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    try ReaderFixture.database(
      url,
      """
      WITH RECURSIVE items(i) AS (SELECT 3 UNION ALL SELECT i+1 FROM items WHERE i<350)
      INSERT INTO ZCLOUDRECORDING(Z_PK,ZPATH,ZDATE)
      SELECT i,'recording-'||i||'.m4a',699999999-i FROM items;
      INSERT INTO ZCLOUDRECORDING(Z_PK,ZPATH,ZDATE,ZISPRIVATE) VALUES
        (351,'\(root.path)/one.m4a',1,0),
        (352,'TWO.M4A',2,1);
      """)
    let adapter = VoiceMemosSourceAdapter(recordingsDirectory: root)
    let records = try await adapter.listVoiceMemos()
    for name in ["one.m4a", "two.m4a"] {
      #expect(!records.contains { $0.rawRecordKey == name })
      #expect(try await adapter.readVoiceMemo(matching: .exact(name)) == nil)
    }
  }

  @Test func unsupportedRestrictionsFailClosed() async throws {
    let url = try library()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try ReaderFixture.database(
      url, "ALTER TABLE ZCLOUDRECORDING ADD COLUMN ZPROTECTEDCONTENT INTEGER DEFAULT 1")
    let adapter = VoiceMemosSourceAdapter(recordingsDirectory: url.deletingLastPathComponent())
    await #expect(throws: ReaderError.unsupported) { try await adapter.listVoiceMemos() }
  }

  @Test func suppressPathsCredentialsAndBinaryTranscriptsBeforeSearch() async throws {
    let url = try library()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try ReaderFixture.database(
      url,
      """
      UPDATE ZCLOUDRECORDING SET ZCUSTOMLABEL = 'file:///Users/Example/path',
        ZTRANSCRIPT = CAST('bplist00BinaryHidden' AS BLOB) WHERE Z_PK = 1;
      UPDATE ZCLOUDRECORDING SET ZCUSTOMLABEL = 'one-time code 456789',
        ZTRANSCRIPT = 'Found %252FUsers%252FExample%252Fpath' WHERE Z_PK = 2;
      INSERT INTO ZCLOUDRECORDING(Z_PK,ZPATH,ZTRANSCRIPT) VALUES
        (3,'three.m4a','BinaryHidden'||char(0)||'trailing'),
        (4,'four.m4a','BinaryHidden'||hex(zeroblob(90000)));
      """)
    let adapter = VoiceMemosSourceAdapter(recordingsDirectory: url.deletingLastPathComponent())
    let records = try await adapter.listVoiceMemos()
    #expect(records.count == 4)
    for memo in records {
      #expect(memo.title == "Voice Memo")
      #expect(memo.payload == .voiceMemo(durationMs: 5000, transcript: nil))
    }
  }

  @Test func missingIndexInvalidatesQueuedRecording() async throws {
    let url = try library()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let adapter = VoiceMemosSourceAdapter(recordingsDirectory: url.deletingLastPathComponent())
    let memo = try #require(try await adapter.readVoiceMemo(matching: .exact("one.m4a")))
    try FileManager.default.moveItem(at: url, to: url.appendingPathExtension("moved"))
    await #expect(throws: MCPErrorPayload.itemUnavailable()) { try await adapter.verify([memo]) }
  }

  @Test func expiredBudgetAndCancellation() async throws {
    let url = try library()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let adapter = VoiceMemosSourceAdapter(recordingsDirectory: url.deletingLastPathComponent())
    await #expect(throws: ReaderError.busy) {
      try await MCPReadBudget.$deadline.withValue(.now) { try await adapter.listVoiceMemos() }
    }
    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await adapter.listVoiceMemos()
    }
    await #expect(throws: CancellationError.self) { try await task.value }
  }
}
