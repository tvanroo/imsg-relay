import Foundation
import SQLite
import Testing

@testable import PhotosRelayCore

@Suite("Scoped Photos search and preview tokens")
struct PhotosTokenScopeTests {
  private let first = "ABCDEF00-1234-5678-9ABC-DEF012345678"
  private let second = "ABCD1234-56FF-FFFF-9812-FFFFAABBCCDD"

  private func fixture(split: Bool) throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(
      at: root.appendingPathComponent("search"), withIntermediateDirectories: true)
    let psi = try Connection(root.appendingPathComponent("search/psi.sqlite").path)
    if split {
      // Independently computed signed little-endian halves, including two negative halves.
      try psi.execute(
        """
        CREATE TABLE assets (uuid_0 INTEGER, uuid_1 INTEGER, hidden INTEGER DEFAULT 0);
        CREATE INDEX halves ON assets(uuid_0,uuid_1);
        INSERT INTO assets VALUES (8671175384478240171,8671175388503653530,0),
          (-729270792789,-2464388552964762984,0),
          (-729270792789,8671175388503653530,0);
        CREATE TABLE groups (normalized_string TEXT);
        """)
    } else {
      try psi.execute(
        """
        CREATE TABLE assets (uuid TEXT, hidden INTEGER DEFAULT 0);
        CREATE INDEX ids ON assets(uuid);
        INSERT INTO assets VALUES ('\(first.lowercased())',0),('\(second)',0),('bad',0);
        CREATE TABLE groups (content_string TEXT);
        """)
    }
    try psi.execute(
      """
      CREATE TABLE ga (assetid INTEGER, groupid INTEGER);
      CREATE INDEX links ON ga(assetid);
      INSERT INTO groups VALUES (' Jasper '),('jasper'),('Jasper mountains'),('Other');
      INSERT INTO ga VALUES (1,1),(1,2),(2,3),(3,4);
      """)
    let main = try Connection(root.appendingPathComponent("Photos.sqlite").path)
    try main.execute(
      """
      CREATE TABLE ZASSET (Z_PK INTEGER PRIMARY KEY, ZUUID TEXT, ZHIDDEN INTEGER,
        ZTRASHEDSTATE INTEGER, ZDELETED INTEGER, ZDATECREATED REAL);
      CREATE TABLE ZADDITIONALASSETATTRIBUTES (ZASSET INTEGER, ZTITLE TEXT);
      INSERT INTO ZASSET VALUES (1,'\(first)',0,0,0,1),(2,'\(second)',0,0,0,2);
      INSERT INTO ZADDITIONALASSETATTRIBUTES VALUES (1,'Blue ridge'),(2,'Blue skies');
      """)
    return root
  }

  @Test(
    "Token lookups bind exact IDs, preserve pairing and reject empty scope",
    arguments: [true, false])
  func tokens(split: Bool) throws {
    let root = try fixture(split: split)
    defer { try? FileManager.default.removeItem(at: root) }
    func tokens(_ scope: Set<String>, archive: Bool = false) -> [String: [String]] {
      LivePhotosSQLiteEnricher.loadPSISearchTokens(
        photosSQLitePath: root.appendingPathComponent("Photos.sqlite").path, targetUUIDs: scope,
        archive: archive)
    }
    #expect(tokens([first.lowercased()]) == [first: ["Jasper"]])
    #expect(tokens([second]) == [second: ["Jasper mountains"]])
    #expect(tokens([first, second]).count == 2)
    #expect(tokens([first, "bad"]).isEmpty)
    #expect(tokens([""]).isEmpty)
    #expect(tokens([]).isEmpty)
    var many = Set((0..<501).map { _ in UUID().uuidString })
    many.insert(second)
    #expect(tokens(many).isEmpty)
    #expect(tokens(many, archive: true) == [second: ["Jasper mountains"]])
    let psi = try Connection(root.appendingPathComponent("search/psi.sqlite").path)
    try psi.execute("UPDATE assets SET hidden=1 WHERE rowid=2")
    #expect(tokens([second]).isEmpty)
  }

  @Test(
    "Both search paths reject hidden, trashed, deleted and stale hits", arguments: [true, false])
  func visibility(split: Bool) async throws {
    let root = try fixture(split: split)
    defer { try? FileManager.default.removeItem(at: root) }
    let path = root.appendingPathComponent("Photos.sqlite").path
    let lookup = LivePhotosSQLiteEnricher(databasePath: path)
    let db = try Connection(path)
    #expect(await lookup.searchMatchingUUIDs(query: "jasper mountains", limit: 1) == [second])
    #expect(await lookup.searchMatchingUUIDs(query: "blue", limit: 1) == [second])
    for flag in ["ZHIDDEN", "ZTRASHEDSTATE", "ZDELETED"] {
      try db.execute("UPDATE ZASSET SET \(flag)=1 WHERE Z_PK=2")
      #expect(await lookup.searchMatchingUUIDs(query: "jasper", limit: 5) == [first])
      #expect(await lookup.searchMatchingUUIDs(query: "blue", limit: 5) == [first])
      try db.execute("UPDATE ZASSET SET \(flag)=0 WHERE Z_PK=2")
    }
    try db.execute("DELETE FROM ZASSET WHERE Z_PK=2")
    #expect(await lookup.searchMatchingUUIDs(query: "mountains", limit: 10).isEmpty)
  }

  @Test("Invalid requests and wildcard characters never broaden the search")
  func invalid() async throws {
    let root = try fixture(split: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let lookup = LivePhotosSQLiteEnricher(
      databasePath: root.appendingPathComponent("Photos.sqlite").path)
    for query in ["", "%%", "__", "blue\0ridge", String(repeating: "x", count: 513)] {
      #expect(await lookup.searchMatchingUUIDs(query: query, limit: 10).isEmpty)
    }
    #expect(await lookup.searchMatchingUUIDs(query: "blue", limit: 0).isEmpty)
  }
}
