import Foundation
import SQLite3
import Testing

@testable import RelayReadModel

struct ReadOnlyStoreTests {
  private func withDatabase(_ test: (URL) throws -> Void) throws {
    let folder = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
      .appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("Fixture.sqlite")
    try ReaderFixture.database(
      url,
      """
      CREATE TABLE items(id INTEGER PRIMARY KEY, label TEXT, created REAL, data BLOB);
      CREATE INDEX idx_created ON items(created, label);
      CREATE INDEX idx_partial ON items(label) WHERE label IS NOT NULL;
      CREATE VIEW fake AS SELECT * FROM items;
      CREATE TABLE derived(body TEXT, label TEXT GENERATED ALWAYS AS (body) VIRTUAL);
      INSERT INTO items VALUES(1,'test',1.1,X'CAFE');
      PRAGMA user_version=4;
      """)
    try test(url)
  }

  @Test func schemaChecksAndBinding() throws {
    try withDatabase { url in
      let before = try ReaderPrivacy.snapshot([url])
      let db = try ReadOnlyStore(url)
      #expect(db.userVersion == 4)
      try db.require("ITEMS", columns: ["id", "created", "label"])
      #expect(try db.hasIndex("items", prefix: ["CREATED", "label"]))
      #expect(try !db.hasIndex("items", prefix: ["label"]))
      #expect(throws: ReaderError.unsupported) { try db.require("items", columns: ["locked"]) }
      #expect(throws: ReaderError.unsupported) { try db.columns("fake") }
      #expect(throws: ReaderError.unsupported) { try db.columns("derived") }
      #expect(throws: ReaderError.invalid) { try db.rows("SELECT 1", limit: 251) }
      #expect(throws: ReaderError.invalid) { try db.rows("SELECT 1 AS a, 2 AS A") }
      #expect(throws: ReaderError.invalid) { try db.rows("DELETE FROM items") }
      #expect(throws: ReaderError.invalid) { try db.rows("ATTACH ':memory:' AS other") }
      #expect(throws: ReaderError.invalid) { try db.rows("PRAGMA query_only=OFF") }
      #expect(try db.rows("SELECT * FROM items WHERE label=?", [.text("' OR 1=1")]).isEmpty)
      let record = try #require(db.rows("SELECT * FROM items WHERE id=?", [.int(1)]).first)
      #expect(record.string("label") == "test")
      #expect(record.double("created") == 1.1)
      #expect(record.data("DATA") == Data([0xCA, 0xFE]))
      #expect(try ReaderPrivacy.snapshot([url]) == before)
    }
  }

  @Test func setupProbeChecksOneRow() throws {
    try withDatabase { url in
      #expect(try LiveScopedReaders.checkDatabase(url, table: "items", columns: ["id"]))
      try ReaderFixture.database(url, "DELETE FROM items")
      #expect(try !LiveScopedReaders.checkDatabase(url, table: "items", columns: ["id"]))
      #expect(throws: ReaderError.invalid) {
        try LiveScopedReaders.checkDatabase(url, table: "items; DROP TABLE items", columns: [])
      }
    }
  }

  @Test func walAndMissingSidecars() throws {
    try withDatabase { url in
      var writer: OpaquePointer?
      try #require(sqlite3_open(url.path, &writer) == SQLITE_OK)
      do {
        defer { sqlite3_close(writer) }
        let sql = "PRAGMA journal_mode=WAL; INSERT INTO items(id,label) VALUES(2,'wal');"
        try #require(sqlite3_exec(writer, sql, nil, nil, nil) == SQLITE_OK)
        let before = try ReaderPrivacy.snapshot([url])
        let rows = try ReadOnlyStore(url).rows("SELECT label FROM items WHERE id=2")
        #expect(rows.first?.string("label") == "wal")
        #expect(try ReaderPrivacy.snapshot([url]) == before)
      }
      // SQLite on macOS can retain both sidecars on close. Use a separate
      // fixture to deterministically reproduce a WAL header with no sidecars.
      let incomplete = url.appendingPathExtension("incomplete")
      try FileManager.default.copyItem(at: url, to: incomplete)
      #expect(throws: ReaderError.busy) { try ReadOnlyStore(incomplete) }
      for suffix in ["-wal", "-shm"] {
        #expect(!FileManager.default.fileExists(atPath: incomplete.path + suffix))
      }
    }
  }

  @Test func rejectsSymlinksAndChanges() throws {
    try withDatabase { url in
      let link = url.deletingLastPathComponent().appendingPathComponent("link")
      try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
      #expect(throws: ReaderError.denied) { try ReadOnlyStore(link) }
      #expect(throws: ReaderError.tooLarge) { try ReaderPrivacy.data(url, maxBytes: 10) }
      let before = try ReaderPrivacy.snapshot([url])
      try ReaderFixture.database(url, "CREATE TABLE changed(x INTEGER)")
      #expect(try ReaderPrivacy.snapshot([url]) != before)
    }
  }

  @Test func lockAndDeadline() throws {
    try withDatabase { url in
      #expect(throws: ReaderError.busy) { try ReadOnlyStore(url, deadline: .now) }
      let query = """
        WITH RECURSIVE nums(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM nums)
        SELECT SUM(n) FROM nums
        """
      #expect(throws: ReaderError.busy) {
        try ReadOnlyStore(url, deadline: .now.advanced(by: .milliseconds(20))).rows(query)
      }
      var writer: OpaquePointer?
      try #require(sqlite3_open(url.path, &writer) == SQLITE_OK)
      defer { sqlite3_close(writer) }
      try #require(sqlite3_exec(writer, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK)
      #expect(throws: ReaderError.busy) { try ReadOnlyStore(url) }
    }
  }

  @Test func cancellation() async {
    let task = Task {
      while !Task.isCancelled { await Task.yield() }
      return try ReadOnlyStore(URL(fileURLWithPath: "/invalid-fixture")).userVersion
    }
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
  }

  @Test func privacyBeforeMatching() {
    #expect(ReaderPrivacy.clean("Pasta\u{0} and coffee") == "Pasta and coffee")
    #expect(ReaderPrivacy.clean("Cafe\u{301}") == "Café")
    #expect(ReaderPrivacy.key("ab", "c") != ReaderPrivacy.key("a", "bc"))
    for sample in [
      "PIN: 0042", "otp 2-2-4-3", "verifica\u{0}tion code 1234",
      "https://example.invalid/reset/secret", "https://example.invalid/?next=private",
      "https://example.invalid/%61uth/sign-in", "key is 123456", "pＡSSw０rd=123456",
      "456-789", "0312", "otpauth://totp/service", #"{"api_key": "fixture"}"#,
      "https://example.invalid/%2561uth/fixture", "postgres://fixture:private@db",
      "backup codes are confidential", "client_secret=secret", "do not share this code",
      String(repeating: "a", count: 3000) + " bearer private",
    ] {
      #expect(ReaderPrivacy.clean(sample).isEmpty)
    }
  }
}
