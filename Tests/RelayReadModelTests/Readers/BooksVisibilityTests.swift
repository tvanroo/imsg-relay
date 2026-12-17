import Foundation
import Testing

@testable import RelayReadModel

extension BooksReaderTests {
  @Test(
    "A second copy of an annotation UUID invalidates the original, even after deletion",
    arguments: [0, 1])
  func ambiguousAnnotation(deleted: Int) async throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.documents) }
    let id = try await fixture.resources()[0].id
    let request = ReaderFixture.request(
      .books, ids: [id], fields: ["notes", "highlights"], full: true)
    let old = try await fixture.reader.page(request)
    try #require(old.records.count == 2)
    try ReaderFixture.database(
      fixture.annotations,
      """
      INSERT INTO ZAEANNOTATION VALUES
        (8,'private-one','a',600000010,2,\(deleted),'Replacement','Replacement');
      """)
    #expect(try await fixture.reader.page(request).records.isEmpty)
    for record in old.records {
      #expect(
        try await fixture.reader.read(rawRecordKey: record.rawRecordKey, request: request) == nil)
    }
    let search = ReaderFixture.request(
      .books, ids: [id], fields: ["notes"], full: true, query: "apricot")
    #expect(try await fixture.reader.page(search).records.isEmpty)
  }

  @Test("Standalone books, temporary titles and series respect the effective library visibility")
  func seriesVisibility() async throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.documents) }
    try ReaderFixture.database(
      fixture.library,
      """
      ALTER TABLE ZBKLIBRARYASSET ADD ZISEPHEMERAL INTEGER DEFAULT 0;
      ALTER TABLE ZBKLIBRARYASSET ADD ZSERIESCONTAINER INTEGER;
      ALTER TABLE ZBKLIBRARYASSET ADD ZSERIESID TEXT;
      ALTER TABLE ZBKLIBRARYASSET ADD ZSERIESISHIDDEN INTEGER DEFAULT 0;
      UPDATE ZBKLIBRARYASSET SET ZSERIESISHIDDEN=NULL WHERE Z_PK=1;
      UPDATE ZBKLIBRARYASSET SET ZSERIESID='series',ZSERIESCONTAINER=9 WHERE Z_PK=2;
      INSERT INTO ZBKLIBRARYASSET VALUES
        (9,'series','Visible series','River',600000000,0,0,0,0,NULL,'series',0),
        (10,'preview','Temporary','River',600000000,0,0,0,1,NULL,NULL,0),
        (11,'unknown-series','Unknown','River',600000000,0,0,0,0,NULL,'other',NULL),
        (12,'missing','Orphan','River',600000000,0,0,0,0,999,'other',0);
      """)
    let assets = try await fixture.reader.resources()
    #expect(assets.count == 3)
    #expect(assets.contains { $0.id.hasPrefix("1-") })
    let id = try #require(assets.first { $0.id.hasPrefix("2-") }?.id)
    let request = ReaderFixture.request(.books, ids: [id], fields: ["notes"], full: true)
    let old = try #require(try await fixture.reader.page(request).records.first)
    try ReaderFixture.database(
      fixture.library, "UPDATE ZBKLIBRARYASSET SET ZISHIDDEN=1 WHERE Z_PK=9;")
    #expect(await fixture.reader.status(for: request.selection) == .restricted)
    #expect(try await fixture.reader.page(request).records.isEmpty)
    #expect(try await fixture.reader.read(rawRecordKey: old.rawRecordKey, request: request) == nil)
  }

  @Test("Bound only the approved annotation kind before sorting and preserve direct lookup")
  func boundedAnnotations() async throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.documents) }
    let id = try await fixture.resources()[0].id
    try ReaderFixture.database(
      fixture.annotations,
      """
      WITH RECURSIVE generated(n) AS (SELECT 10 UNION ALL SELECT n+1 FROM generated WHERE n<8200)
      INSERT INTO ZAEANNOTATION SELECT n,'private-one','entry-'||n,600000000+n,2,0,'More quotes',NULL FROM generated;
      """)
    let quotes = ReaderFixture.request(.books, ids: [id], fields: ["highlights"], full: true)
    let old = try #require(try await fixture.reader.page(quotes).records.first)
    try ReaderFixture.database(
      fixture.annotations,
      """
      INSERT INTO ZAEANNOTATION VALUES (8201,'private-one','extra',600008201,2,0,'Added',NULL);
      """)
    await #expect(throws: MCPErrorPayload.resultTooLarge()) {
      try await fixture.reader.page(quotes)
    }
    let notes = ReaderFixture.request(.books, ids: [id], fields: ["notes"], full: true)
    #expect(try await fixture.reader.page(notes).records.count == 1)
    #expect(try await fixture.reader.read(rawRecordKey: old.rawRecordKey, request: quotes) != nil)
  }
}

extension BooksReaderTests {
  @Test("Reject deleted siblings in either UUID spelling and embedded zero bytes")
  func malformedAndDeletedIDs() async throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.documents) }
    let id = try await fixture.resources()[0].id
    try ReaderFixture.database(
      fixture.annotations,
      """
      UPDATE ZAEANNOTATION SET ZANNOTATIONUUID='063f177f-e0df-4d0b-bbf4-a77d7e2fe153' WHERE Z_PK=1;
      INSERT INTO ZAEANNOTATION VALUES
        (8,NULL,'063F177F-E0DF-4D0B-BBF4-A77D7E2FE153',600000010,2,1,NULL,NULL),
        (9,'private-one','good'||char(0)||'bad',600000011,2,0,NULL,'Malformed'),
        (10,'private-one','aabbccdd-e0df-4d0b-bbf4-a77d7e2fe153',600000013,2,0,NULL,'Mixed'),
        (11,'private-one','aAbBcCdD-e0df-4d0b-bbf4-a77d7e2fe153',600000014,2,1,NULL,NULL);
      """)
    let request = ReaderFixture.request(.books, ids: [id], fields: ["notes"], full: true)
    #expect(try await fixture.reader.page(request).records.isEmpty)
  }

  @Test("A missing annotation identity index leaves approved title access intact")
  func missingIdentityIndex() async throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.documents) }
    let id = try await fixture.resources()[0].id
    try ReaderFixture.database(fixture.annotations, "DROP INDEX annotationUUID;")
    let notes = ReaderFixture.request(.books, ids: [id], fields: ["notes"], full: true)
    #expect(await fixture.reader.status(for: notes.selection) == .restricted)
    let mixed = ReaderFixture.request(.books, ids: [id], fields: ["notes", "library"], full: true)
    let page = try await fixture.reader.page(mixed)
    #expect(page.records.map(\.title) == ["Orchards"])
  }
}
