import Foundation
import RelayReadModel
import SQLite3
import Testing

@testable import IMsgRelayApp

@Suite("Voice Memos setup")
struct VoiceMemosReadinessTests {
  private func execute(_ root: URL, _ sql: String) throws {
    var db: OpaquePointer?
    let status = sqlite3_open(root.appendingPathComponent("CloudRecordings.db").path, &db)
    defer { sqlite3_close(db) }
    guard status == SQLITE_OK, sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
      throw ReaderError.invalid
    }
  }

  @Test func onlyMatchingEligibleMediaAndSanitizedTextAreReady() throws {
    let files = FileManager.default
    let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try files.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: root) }
    let adapter = VoiceMemosSourceAdapter(recordingsDirectory: root)

    func check(_ state: SourceReadiness.State, _ fragment: String) throws {
      let result = try SourceReadinessProbe.voiceMemos(adapter)
      #expect(result.state == state)
      #expect(result.detail.contains(fragment))
      #expect(!result.detail.contains("PRIVATE"))
      #expect(!result.detail.contains(root.path))
    }

    let media = root.appendingPathComponent("PRIVATE-audio.m4a")
    let other = root.appendingPathComponent("PRIVATE-other.m4a")
    // Only file metadata is checked. No playable recording is needed.
    try Data([1]).write(to: other)
    try execute(
      root,
      """
      CREATE TABLE ZCLOUDRECORDING (
        Z_PK INTEGER PRIMARY KEY, ZPATH TEXT, ZDATE REAL DEFAULT 700000000,
        ZDURATION REAL DEFAULT 5, ZCUSTOMLABEL TEXT DEFAULT 'PRIVATE title', ZTRANSCRIPT BLOB,
        ZDELETIONDATE REAL, ZISPRIVATE INTEGER DEFAULT 0);
      INSERT INTO ZCLOUDRECORDING (Z_PK, ZPATH, ZTRANSCRIPT, ZISPRIVATE)
        VALUES (1, 'PRIVATE-other.m4a', 'PRIVATE text', 1);
      """)
    try check(.empty, "No eligible recording")
    try execute(
      root,
      "INSERT INTO ZCLOUDRECORDING (Z_PK, ZPATH) VALUES (2, 'PRIVATE-audio.m4a')")
    try check(.limited, "Only recording metadata")
    try execute(root, "UPDATE ZCLOUDRECORDING SET ZTRANSCRIPT = 'PRIVATE text' WHERE Z_PK = 2")
    try check(.limited, "no local audio file")
    try files.createSymbolicLink(at: media, withDestinationURL: other)
    try check(.limited, "no local audio file")
    try files.removeItem(at: media)
    try Data().write(to: media)
    try check(.limited, "no local audio file")
    try Data([1]).write(to: media)
    try check(.ready, "a readable transcript")
    for value in ["NULL", "'  '", "'/PRIVATE/file'", "'verification code'", "X'FFFF'"] {
      try execute(root, "UPDATE ZCLOUDRECORDING SET ZTRANSCRIPT = \(value) WHERE Z_PK = 2")
      try check(.limited, "no readable transcript")
    }

    try execute(
      root, "UPDATE ZCLOUDRECORDING SET ZPATH = 'PRIVATE-text.m4a', ZISPRIVATE = 0 WHERE Z_PK = 1")
    try check(.limited, "different recordings")
    try execute(root, "UPDATE ZCLOUDRECORDING SET ZTRANSCRIPT = 'PRIVATE text' WHERE Z_PK = 2")
    try check(.ready, "a readable transcript")
    try execute(
      root,
      """
      WITH RECURSIVE items(n) AS (VALUES(1) UNION ALL SELECT n + 1 FROM items WHERE n < 16)
      INSERT INTO ZCLOUDRECORDING (ZPATH, ZDATE)
        SELECT 'PRIVATE-' || n || '.m4a', 700000000 + n FROM items;
      """)
    try check(.limited, "Only recording metadata")
    try execute(root, "UPDATE ZCLOUDRECORDING SET ZDELETIONDATE = 1 WHERE ZDATE > 700000000")
    try check(.ready, "a readable transcript")
    try execute(root, "ALTER TABLE ZCLOUDRECORDING ADD COLUMN ZUNKNOWNRESTRICTION INTEGER")
    #expect(throws: ReaderError.unsupported) {
      try SourceReadinessProbe.voiceMemos(adapter)
    }
  }
}
