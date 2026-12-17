import Foundation
import SQLite
import Testing

@testable import PhotosRelayCore

@Suite("Scoped Photo metadata")
struct PhotosTargetMetadataTests {
  private let first = "ABCD1234-0000-4000-8000-000000000001"
  private let other = "ABCD1234-0000-4000-8000-000000000002"

  private func fixture(_ url: URL) throws -> Connection {
    let db = try Connection(url.path)
    try db.execute(
      """
      CREATE TABLE ZASSET (Z_PK INTEGER PRIMARY KEY, ZUUID TEXT, ZADDITIONALATTRIBUTES INTEGER,
        ZHIDDEN INTEGER DEFAULT 0, ZTRASHEDSTATE INTEGER DEFAULT 0, ZISDELETED INTEGER DEFAULT 0);
      CREATE INDEX assetUUID ON ZASSET(ZUUID);
      CREATE TABLE ZADDITIONALASSETATTRIBUTES (Z_PK INTEGER PRIMARY KEY, ZTITLE TEXT, ZASSET INTEGER);
      CREATE TABLE ZKEYWORD (Z_PK INTEGER PRIMARY KEY, ZTITLE TEXT);
      CREATE TABLE Z_1KEYWORDS (Z_1ADDITIONALASSETATTRIBUTES INTEGER, Z_40KEYWORDS INTEGER);
      CREATE INDEX keywordsByAsset ON Z_1KEYWORDS(Z_1ADDITIONALASSETATTRIBUTES);
      CREATE TABLE ZDETECTEDFACE (ZASSETFORFACE INTEGER, ZPERSONFORFACE INTEGER, ZCENTERX REAL,
        ZCENTERY REAL, ZSIZE REAL, ZHIDDEN INTEGER, ZISDETACHED INTEGER);
      CREATE INDEX facesByAsset ON ZDETECTEDFACE(ZASSETFORFACE);
      CREATE TABLE ZPERSON (Z_PK INTEGER PRIMARY KEY, ZFULLNAME TEXT, ZHIDDEN INTEGER, ZISDETACHED INTEGER);
      INSERT INTO ZASSET (Z_PK, ZUUID, ZADDITIONALATTRIBUTES) VALUES (1,'\(first)',11),(2,'\(other.lowercased())',12);
      INSERT INTO ZADDITIONALASSETATTRIBUTES VALUES (11,'Selected',1),(12,'Other',2);
      INSERT INTO ZKEYWORD VALUES (1,'Travel'),(2,'Other');
      INSERT INTO Z_1KEYWORDS VALUES (11,1),(12,2);
      INSERT INTO ZPERSON VALUES (1,'Visible',0,0),(2,'Hidden',1,0),(3,'Detached',0,1),(4,'Other',0,0);
      INSERT INTO ZDETECTEDFACE VALUES
        (1,1,0.4,0.25,0.2,0,0),(1,2,0.5,0.5,0.3,0,0),(1,3,0.1,0.5,0.1,0,0),
        (1,4,0.5,0.5,0.1,1,0),(1,4,0.5,0.5,0.1,0,1),(1,4,0.5,0.5,0.1,NULL,0),
        (2,4,0.5,0.5,0.1,0,0);
      """)
    return db
  }

  private var url: URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).sqlite")
  }

  @Test func selectedFacesKeywordsAndNames() async throws {
    let file = url
    defer { try? FileManager.default.removeItem(at: file) }
    _ = try fixture(file)
    let before = try Data(contentsOf: file)
    let reader = LivePhotosSQLiteEnricher(databasePath: file.path)
    let result = await reader.metadataByUUID(for: [first.lowercased(), first])
    #expect(Set(result.records.keys) == [first])
    let record = try #require(result.records[first])
    #expect(record.title == "Selected")
    #expect(record.keywords == ["Travel"])
    #expect(record.faceRegions.map(\.personName) == ["Visible"])
    #expect(record.faceRegions.first?.centerY == 0.75)
    #expect(await reader.metadataByUUID(for: [other]).records[other]?.title == "Other")
    #expect(try Data(contentsOf: file) == before)
  }

  @Test func hiddenAndAmbiguousTargets() async throws {
    let file = url
    defer { try? FileManager.default.removeItem(at: file) }
    let db = try fixture(file)
    let reader = LivePhotosSQLiteEnricher(databasePath: file.path)
    for column in ["ZHIDDEN", "ZTRASHEDSTATE", "ZISDELETED"] {
      for state in ["1", "NULL"] {
        try db.execute("UPDATE ZASSET SET \(column) = \(state) WHERE Z_PK=1")
        let found = await reader.metadataByUUID(for: [first, other])
        #expect(Set(found.records.keys) == [other])
      }
      try db.execute("UPDATE ZASSET SET \(column) = 0 WHERE Z_PK=1")
    }
    try db.execute("INSERT INTO ZASSET VALUES (3, '\(first.lowercased())', 12, 1, 0, 0)")
    #expect(await reader.metadataByUUID(for: [first]).records.isEmpty)
  }

  @Test func invalidScopeNeverRequestsAnEntireLibrary() async throws {
    let file = url
    defer { try? FileManager.default.removeItem(at: file) }
    _ = try fixture(file)
    let reader = LivePhotosSQLiteEnricher(databasePath: file.path)
    for ids in [[], ["invalid"], [""], [first, "not-a-uuid"]] {
      #expect(await reader.metadataByUUID(for: ids).records.isEmpty)
    }
  }
}

extension PhotosTargetMetadataTests {
  @Test func archiveAndTargetLimitsAreIndependent() async throws {
    let file = url
    defer { try? FileManager.default.removeItem(at: file) }
    let db = try fixture(file)
    try db.execute("UPDATE ZASSET SET ZHIDDEN=1 WHERE Z_PK=1")
    let ids = (0..<500).map { _ in UUID().uuidString }
    try db.transaction {
      let insert = try db.prepare("INSERT INTO ZASSET (ZUUID) VALUES (?)")
      for id in ids { try insert.run(id) }
    }
    let reader: any PhotosMetadataProviding = LivePhotosSQLiteEnricher(databasePath: file.path)
    #expect(await reader.metadataByUUID(for: ids).records.count == 500)
    #expect(await reader.metadataByUUID(for: [first] + ids).records.isEmpty)
    #expect(await reader.metadataForArchive(for: [first]).records[first]?.title == "Selected")
    let batch = await reader.metadataForArchive(for: [first] + ids)
    #expect(batch.records.count == 501)
    #expect(batch.records[first]?.keywords == ["Travel"])
    #expect(batch.records[other] == nil)
  }

  @Test func lockedDatabaseRecovers() async throws {
    let file = url
    defer { try? FileManager.default.removeItem(at: file) }
    let db = try fixture(file)
    let reader = LivePhotosSQLiteEnricher(databasePath: file.path)
    try db.execute("BEGIN EXCLUSIVE")
    let start = ContinuousClock.now
    let blocked = await reader.metadataByUUID(for: [first])
    let elapsed = start.duration(to: .now)
    try db.execute("ROLLBACK")
    #expect(blocked.records.isEmpty)
    #expect(elapsed < .seconds(1))
    #expect(await reader.metadataByUUID(for: [first]).records[first]?.title == "Selected")
  }

  @Test func protectedAssociationsAndUnrelatedOversizedValues() async throws {
    let file = url
    defer { try? FileManager.default.removeItem(at: file) }
    let db = try fixture(file)
    try db.execute(
      """
      UPDATE ZADDITIONALASSETATTRIBUTES SET ZTITLE = CAST(zeroblob(2200000) AS TEXT) WHERE Z_PK=12;
      UPDATE ZKEYWORD SET ZTITLE = CAST(zeroblob(2200000) AS TEXT) WHERE Z_PK=2;
      INSERT INTO ZPERSON VALUES (10,CAST(zeroblob(2200000) AS TEXT),0,0);
      INSERT INTO ZDETECTEDFACE VALUES (2,10,0.5,0.5,0.1,0,0);
      """)
    let reader = LivePhotosSQLiteEnricher(databasePath: file.path)
    let record = await reader.metadataByUUID(for: [first]).records[first]
    #expect(record?.title == "Selected")
    #expect(record?.keywords == ["Travel"])
    #expect(record?.faceRegions.map(\.personName) == ["Visible"])
    try db.execute(
      """
      ALTER TABLE ZKEYWORD ADD COLUMN ZDELETEDDATE REAL;
      UPDATE ZKEYWORD SET ZDELETEDDATE=1 WHERE Z_PK=1;
      UPDATE ZPERSON SET ZHIDDEN=NULL WHERE Z_PK=1;
      """)
    let withheld = try #require(await reader.metadataByUUID(for: [first]).records[first])
    #expect(withheld.keywords.isEmpty)
    #expect(withheld.faceRegions.isEmpty)
    try db.execute("UPDATE ZADDITIONALASSETATTRIBUTES SET ZASSET=2 WHERE Z_PK=11")
    #expect(await reader.metadataByUUID(for: [first]).records[first]?.title == nil)
  }
}
