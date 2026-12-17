import Foundation
import Testing

@testable import RelayReadModel

@Suite("Scoped Apple Books reader")
struct BooksReaderTests {
  struct Fixture {
    let documents: URL
    let library: URL
    let annotations: URL
    let reader: BooksReader

    init() throws {
      let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        .appendingPathComponent(UUID().uuidString)
      documents = root
      reader = BooksReader(documents: root)
      library = root.appendingPathComponent("BKLibrary/BKLibrary-1-091020131601.sqlite")
      annotations = root.appendingPathComponent("AEAnnotation/AEAnnotation_v1.sqlite")
      for url in [library, annotations] {
        try FileManager.default.createDirectory(
          at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      }
      try ReaderFixture.database(
        library,
        """
        CREATE TABLE Z_METADATA (Z_UUID TEXT);
        INSERT INTO Z_METADATA VALUES ('00000000-0000-4000-8000-000000000001');
        CREATE TABLE ZBKLIBRARYASSET (
          Z_PK INTEGER PRIMARY KEY, ZASSETID TEXT, ZTITLE TEXT, ZAUTHOR TEXT, ZMODIFICATIONDATE REAL,
          ZISLOCKED INTEGER, ZISHIDDEN INTEGER, ZISDELETED INTEGER DEFAULT 0
        );
        CREATE INDEX bookKey ON ZBKLIBRARYASSET (ZASSETID);
        INSERT INTO ZBKLIBRARYASSET VALUES
          (1,'private-one','Orchards','River',600000000,0,0,0),
          (2,'private-two','Orchards','River',600000000,0,0,0),
          (3,'locked','Locked','River',600000000,1,0,0),
          (4,'hidden','Hidden','River',600000000,0,1,0),
          (5,'deleted','Deleted','River',600000000,0,0,1),
          (6,'unknown','Unknown','River',600000000,NULL,0,0),
          (7,'clash','Ambiguous','River',600000000,0,0,0),
          (8,'clash','Ambiguous','River',600000000,0,0,0);
        """)
      try ReaderFixture.database(
        annotations,
        """
        CREATE TABLE Z_METADATA (Z_UUID TEXT);
        INSERT INTO Z_METADATA VALUES ('00000000-0000-4000-8000-000000000002');
        CREATE TABLE ZAEANNOTATION (
          Z_PK INTEGER PRIMARY KEY, ZANNOTATIONASSETID TEXT, ZANNOTATIONUUID TEXT,
          ZANNOTATIONMODIFICATIONDATE REAL, ZANNOTATIONTYPE INTEGER, ZANNOTATIONDELETED INTEGER,
          ZANNOTATIONSELECTEDTEXT TEXT, ZANNOTATIONNOTE TEXT
        );
        CREATE INDEX annotationKey ON ZAEANNOTATION (ZANNOTATIONASSETID,ZANNOTATIONMODIFICATIONDATE);
        CREATE INDEX annotationUUID ON ZAEANNOTATION (ZANNOTATIONUUID);
        INSERT INTO ZAEANNOTATION VALUES
          (1,'private-one','a',600000000,2,0,'Red plum','Green apricot'),
          (2,'private-two','b',600000000,2,0,'Blue sky','Golden pear'),
          (3,'private-one','c',600000001,2,1,'Deleted','Deleted'),
          (4,'orphan','d',600000002,2,0,'Orphan','Orphan'),
          (5,'private-one','e',600000003,1,0,'Not a quote',NULL),
          (6,'private-one','f',600000004,2,0,CAST(zeroblob(65537) AS TEXT),NULL),
          (7,'locked','g',600000005,2,0,'Locked','Locked');
        """)
    }

    func resources() async throws -> [MCPReaderResource] {
      let result = try await reader.resources()
      try #require(result.count == 2)
      return result
    }
  }

  @Test("Search-only matches metadata but never the quote or note, even for identical book labels")
  func metadata() async throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.documents) }
    let resources = try await fixture.resources()
    #expect(resources[0].title == resources[1].title)
    #expect(resources[0].id != resources[1].id)
    let fields: Set<String> = ["library", "highlights", "notes"]
    let request = ReaderFixture.request(
      .books, ids: [resources[0].id], fields: fields, query: "river")
    let page = try await fixture.reader.page(request)
    #expect(page.records.count == 3)
    for item in page.records {
      #expect(item.resourceID == resources[0].id)
      #expect(item.timestamp == Date(timeIntervalSinceReferenceDate: 600_000_000))
      #expect(!item.hasPreview)
      #expect(!item.matchesLiteralQuery("plum"))
      #expect(!item.matchesLiteralQuery("apricot"))
      #expect(!item.matchesLiteralQuery("private-one"))
      if case .books(_, _, let highlight, let note, _) = item.payload {
        #expect(highlight == nil && note == nil)
      } else {
        Issue.record("Unexpected payload")
      }
      let result = try await fixture.reader.read(rawRecordKey: item.rawRecordKey, request: request)
      #expect(result == nil)
    }
    for word in ["plum", "apricot", "sky", "pear"] {
      let search = ReaderFixture.request(
        .books, ids: [resources[0].id], fields: fields, query: word)
      let results = try await fixture.reader.page(search)
      #expect(results.records.isEmpty)
    }
  }

  @Test("Quote and note permissions are independent, including direct reads and cross-book IDs")
  func independentFields() async throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.documents) }
    let resources = try await fixture.resources()
    let first: Set<String> = [resources[0].id]
    let other = ReaderFixture.request(
      .books, ids: [resources[1].id], fields: ["notes", "highlights"], full: true)
    let quotes = ReaderFixture.request(.books, ids: first, fields: ["highlights"], full: true)
    let notes = ReaderFixture.request(.books, ids: first, fields: ["notes"], full: true)
    let page = try await fixture.reader.page(quotes)
    try #require(page.records.count == 1)
    let item = page.records[0]
    #expect(item.matchesLiteralQuery("plum"))
    #expect(!item.matchesLiteralQuery("apricot"))
    if case .books(_, let kind, let highlight, let note, _) = item.payload {
      #expect(kind == "highlight")
      #expect(highlight == "Red plum")
      #expect(note == nil)
    } else {
      Issue.record("Unexpected payload")
    }
    let hidden = ReaderFixture.request(
      .books, ids: first, fields: ["highlights"], full: true, query: "apricot")
    let hiddenPage = try await fixture.reader.page(hidden)
    #expect(hiddenPage.records.isEmpty)
    let detail = try await fixture.reader.read(rawRecordKey: item.rawRecordKey, request: quotes)
    #expect(detail == item)
    for denied in [notes, other] {
      let detail = try await fixture.reader.read(rawRecordKey: item.rawRecordKey, request: denied)
      #expect(detail == nil)
    }
    let notePage = try await fixture.reader.page(notes)
    try #require(notePage.records.count == 1)
    let noteItem = notePage.records[0]
    #expect(!noteItem.matchesLiteralQuery("plum"))
    #expect(noteItem.matchesLiteralQuery("apricot"))
    if case .books(_, let kind, let highlight, let note, _) = noteItem.payload {
      #expect(kind == "note")
      #expect(note == "Green apricot")
      #expect(highlight == nil)
    } else {
      Issue.record("Unexpected payload")
    }
    try ReaderFixture.database(
      fixture.annotations, "UPDATE ZAEANNOTATION SET ZANNOTATIONDELETED=1 WHERE Z_PK=1;")
    let stale = try await fixture.reader.read(rawRecordKey: item.rawRecordKey, request: quotes)
    #expect(stale == nil)
  }

  @Test(
    "Date ties across both stores have stable keyset continuation and mutation invalidates the cursor"
  )
  func continuation() async throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.documents) }
    let ids = Set(try await fixture.resources().map(\.id))
    let fields: Set<String> = ["library", "highlights", "notes"]
    var cursor: String?
    var snapshot: String?
    var seen = Set<String>()
    for _ in 0..<6 {
      let request = ReaderFixture.request(
        .books, ids: ids, fields: fields, cursor: cursor, snapshot: snapshot, limit: 1)
      let page = try await fixture.reader.page(request)
      try #require(page.records.count == 1)
      #expect(seen.insert(page.records[0].rawRecordKey).inserted)
      snapshot = page.snapshot
      cursor = page.nextCursor
      if cursor == nil { break }
    }
    #expect(seen.count == 6)
    #expect(cursor == nil)
    let first = try await fixture.reader.page(
      ReaderFixture.request(.books, ids: ids, fields: fields, limit: 1))
    try ReaderFixture.database(
      fixture.library, "UPDATE ZBKLIBRARYASSET SET ZISHIDDEN=1 WHERE Z_PK=1;")
    let next = ReaderFixture.request(
      .books, ids: ids, fields: fields, cursor: first.nextCursor, snapshot: first.snapshot)
    await #expect(throws: MCPErrorPayload.cursorInvalid()) { try await fixture.reader.page(next) }
  }

  @Test(
    "A replaced annotation store cannot inherit prior grants, and library-only reads remain independent"
  )
  func storeIdentity() async throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.documents) }
    let ids = Set(try await fixture.resources().map(\.id))
    try ReaderFixture.database(
      fixture.annotations,
      """
      UPDATE Z_METADATA SET Z_UUID='00000000-0000-4000-8000-000000000003';
      """)
    let notes = ReaderFixture.request(.books, ids: ids, fields: ["notes"], full: true)
    let result = try await fixture.reader.page(notes)
    #expect(result.records.isEmpty)
    try ReaderFixture.database(fixture.annotations, "DROP INDEX annotationKey;")
    await #expect(throws: ReaderError.unsupported) { try await fixture.reader.page(notes) }
    let metadata = ReaderFixture.request(.books, ids: ids, fields: ["library"])
    let library = try await fixture.reader.page(metadata)
    #expect(library.records.count == 2)
    try ReaderFixture.database(fixture.library, "PRAGMA user_version=7;")
    await #expect(throws: ReaderError.unsupported) { try await fixture.reader.resources() }
    try ReaderFixture.database(fixture.library, "PRAGMA user_version=0;")
    let duplicate = fixture.library.deletingLastPathComponent().appendingPathComponent(
      "BKLibrary_v2.sqlite")
    try FileManager.default.copyItem(at: fixture.library, to: duplicate)
    await #expect(throws: ReaderError.unsupported) { try await fixture.reader.resources() }
  }

  @Test("Sensitive text is suppressed before matching, independently of the other field")
  func redaction() async throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.documents) }
    let id = try await fixture.resources()[0].id
    try ReaderFixture.database(
      fixture.annotations,
      """
      UPDATE ZAEANNOTATION SET ZANNOTATIONNOTE='Verification code 654321 for mango' WHERE Z_PK=1;
      """)
    let request = ReaderFixture.request(
      .books, ids: [id], fields: ["notes", "highlights"], full: true)
    let page = try await fixture.reader.page(request)
    #expect(page.records.contains { $0.matchesLiteralQuery("plum") })
    for item in page.records {
      #expect(!item.matchesLiteralQuery("mango"))
      #expect(!item.matchesLiteralQuery("654321"))
      if case .books(_, _, _, let note, _) = item.payload {
        #expect(note == nil)
      }
    }
    let search = ReaderFixture.request(
      .books, ids: [id], fields: ["notes"], full: true, query: "mango")
    let results = try await fixture.reader.page(search)
    #expect(results.records.isEmpty)
  }

  @Test("Search advances beyond a 250-row window with no matches")
  func deepSearch() async throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.documents) }
    let id = try await fixture.resources()[0].id
    try ReaderFixture.database(
      fixture.annotations,
      """
      WITH RECURSIVE generated(n) AS (SELECT 10 UNION ALL SELECT n+1 FROM generated WHERE n<259)
      INSERT INTO ZAEANNOTATION SELECT n,'private-one','entry-'||n,600000000+n,2,0,'More quotes',NULL FROM generated;
      """)
    let first = ReaderFixture.request(
      .books, ids: [id], fields: ["highlights"], full: true, query: "plum")
    let page = try await fixture.reader.page(first)
    #expect(page.records.isEmpty)
    let cursor = try #require(page.nextCursor)
    let next = ReaderFixture.request(
      .books, ids: [id], fields: ["highlights"], full: true,
      query: "plum", cursor: cursor, snapshot: page.snapshot)
    let result = try await fixture.reader.page(next)
    #expect(result.records.count == 1)
    #expect(result.nextCursor == nil)
  }
}

extension BooksReaderTests {
  @Test(
    "Unverified protection fields invalidate existing reads only for the affected stores",
    arguments: [
      "ZISPRIVATE INTEGER DEFAULT 1", "ZISSENSITIVE INTEGER DEFAULT 1",
      "ZDELETIONDATE REAL DEFAULT 600000001", "ZRESTRICTIONLEVEL INTEGER DEFAULT 0",
      "ZVISIBILITY INTEGER", "ZEXPIRATIONDATE REAL",
    ], [false, true])
  func unknownProtection(column: String, annotations: Bool) async throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.documents) }
    let resources = try await fixture.resources()
    let ids: Set<String> = [resources[0].id]
    let title = ReaderFixture.request(.books, ids: ids, fields: ["library"], full: true)
    let notes = ReaderFixture.request(.books, ids: ids, fields: ["notes"], full: true)
    let book = try #require(try await fixture.reader.page(title).records.first)
    let note = try #require(try await fixture.reader.page(notes).records.first)

    let table = annotations ? "ZAEANNOTATION" : "ZBKLIBRARYASSET"
    try ReaderFixture.database(
      annotations ? fixture.annotations : fixture.library,
      "ALTER TABLE \(table) ADD COLUMN \(column);")

    await #expect(throws: ReaderError.unsupported) { try await fixture.reader.page(notes) }
    await #expect(throws: ReaderError.unsupported) {
      try await fixture.reader.read(rawRecordKey: note.rawRecordKey, request: notes)
    }
    if annotations {
      // A library grant does not need the annotation store. Fresh selections remain title-only.
      let safe = try await fixture.resources()
      #expect(safe.map(\.title) == resources.map(\.title))
      #expect(safe.allSatisfy { $0.id.hasSuffix("-none") })
      #expect(
        try await fixture.reader.read(rawRecordKey: book.rawRecordKey, request: title) == book)
    } else {
      await #expect(throws: ReaderError.unsupported) { try await fixture.reader.resources() }
      await #expect(throws: ReaderError.unsupported) { try await fixture.reader.page(title) }
      await #expect(throws: ReaderError.unsupported) {
        try await fixture.reader.read(rawRecordKey: book.rawRecordKey, request: title)
      }
    }
  }
}

extension BooksReaderTests {
  @Test(
    "Discovery requires a current eligible selection, even when another book has the same title")
  func scopedDiscovery() async throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.documents) }
    let reader = fixture.reader
    let ids = try await fixture.resources().map(\.id)
    let first = MCPResourceSelection(resourceIDs: [ids[0]], fields: ["library"])
    let both = MCPResourceSelection(resourceIDs: Set(ids), fields: ["notes"])
    #expect(await reader.status(for: first) == .authorized)
    #expect(await reader.status(for: both) == .authorized)
    let oversized = MCPResourceSelection(
      resourceIDs: Set((1...251).map { "\($0)-unavailable-none" }), fields: ["library"])
    #expect(await reader.status(for: oversized) == .restricted)
    try ReaderFixture.database(
      fixture.library, "UPDATE ZBKLIBRARYASSET SET ZISLOCKED=1 WHERE Z_PK=1;")
    #expect(await reader.status(for: first) == .restricted)
    #expect(await reader.status(for: both) == .authorized)
    try ReaderFixture.database(
      fixture.library, "UPDATE ZBKLIBRARYASSET SET ZASSETID='new' WHERE Z_PK=2;")
    #expect(await reader.status(for: both) == .restricted)
    try ReaderFixture.database(fixture.library, "PRAGMA user_version=7;")
    #expect(await reader.status() == .restricted)
  }

  @Test(
    "Annotation access requires a matching store, while approved library titles remain readable")
  func partialStoreAccess() async throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.documents) }
    let reader = fixture.reader
    let ids = Set(try await fixture.resources().map(\.id))
    let annotations = ReaderFixture.request(.books, ids: ids, fields: ["notes"], full: true)
    let mixed = ReaderFixture.request(.books, ids: ids, fields: ["library", "notes"], full: true)
    let note = try #require(try await reader.page(annotations).records.first)
    try ReaderFixture.database(
      fixture.annotations, "UPDATE Z_METADATA SET Z_UUID='00000000-0000-4000-8000-000000000003';")
    for missing in [false, true] {
      if missing { try FileManager.default.removeItem(at: fixture.annotations) }
      #expect(await reader.status(for: annotations.selection) == .restricted)
      #expect(await reader.status(for: mixed.selection) == .authorized)
      let titles = try await reader.page(mixed)
      #expect(titles.records.count == 2)
      #expect(titles.records.allSatisfy { $0.rawRecordKey.hasPrefix("0.") })
      if !missing {
        #expect(try await reader.read(rawRecordKey: note.rawRecordKey, request: mixed) == nil)
      }
    }
  }

  @Test(
    "A second annotation database invalidates a queued reply without changing the original file")
  func verifyActiveAnnotationStore() async throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.documents) }
    let ids = Set(try await fixture.resources().map(\.id))
    let mixed = ReaderFixture.request(.books, ids: ids, fields: ["library", "notes"], full: true)
    let checks = MCPAuthorizationChecks()
    let page = try await MCPReadBudget.$checks.withValue(checks) {
      try await fixture.reader.page(mixed)
    }
    #expect(page.records.count == 4)
    try await checks.verifyInputs()
    let duplicate = fixture.annotations.deletingLastPathComponent().appendingPathComponent(
      "AEAnnotation_v2.sqlite")
    try FileManager.default.copyItem(at: fixture.annotations, to: duplicate)
    await #expect(throws: MCPErrorPayload.serviceUnavailable()) { try await checks.verifyInputs() }
    #expect(try await fixture.reader.page(mixed).records.count == 2)
  }
}

extension BooksReaderTests {
  @Test func reusedRowRequiresANewSelectionAndDoesNotBlockOtherBooks() async throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.documents) }
    let old = try await fixture.resources().map(\.id)
    try ReaderFixture.database(
      fixture.library, "UPDATE ZBKLIBRARYASSET SET ZASSETID='new' WHERE Z_PK=1;")
    let current = try await fixture.resources().map(\.id)
    let titles = ReaderFixture.request(.books, ids: Set(old), fields: ["library"])
    let stillApproved = try await fixture.reader.page(titles)
    #expect(stillApproved.records.map(\.resourceID) == [old[1]])
    let added = ReaderFixture.request(.books, ids: Set(old + current), fields: ["library"])
    #expect(await fixture.reader.status(for: added.selection) == .authorized)
    let result = try await fixture.reader.page(added)
    #expect(Set(result.records.compactMap(\.resourceID)) == Set(current))
  }
}
