import Foundation
import Testing

@testable import RelayReadModel

@Suite("Podcasts source")
struct PodcastsReaderTests {
  final class Library {
    let group: URL
    let db: URL
    let file: URL
    let reader: PodcastsReader

    init() throws {
      // Foundation can shorten /private/var back to /var, a symlink rejected by O_NOFOLLOW_ANY.
      #if os(macOS)
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
      #else
        let root = FileManager.default.temporaryDirectory
      #endif
      group = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
      db = group.appendingPathComponent("Documents/MTLibrary.sqlite")
      file = group.appendingPathComponent("Library/Cache/Assets/TTML/chapter-one-23.ttml")
      reader = PodcastsReader(group: group)
      for fileURL in [db, file] {
        try FileManager.default.createDirectory(
          at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
      }
      try ReaderFixture.database(
        db,
        """
        CREATE TABLE Z_METADATA(Z_UUID TEXT);
        INSERT INTO Z_METADATA VALUES ('1406CCF4-70F2-4C6D-9CD1-A99958A0A93B');
        CREATE TABLE ZMTPODCAST(Z_PK INTEGER PRIMARY KEY, ZUUID TEXT, ZTITLE TEXT,
          ZSTORECOLLECTIONID INTEGER, ZISDELETED INTEGER);
        CREATE INDEX showID ON ZMTPODCAST(ZUUID);
        CREATE TABLE ZMTEPISODE(Z_PK INTEGER PRIMARY KEY, ZPODCASTUUID TEXT, ZGUID TEXT,
          ZTITLE TEXT, ZSTORETRACKID INTEGER, ZLASTDATEPLAYED REAL, ZPLAYHEAD REAL,
          ZISBOOKMARKED INTEGER, ZLASTBOOKMARKEDDATE REAL, ZCURRENTMEDIAENCLOSURE INTEGER,
          ZISDELETED INTEGER);
        CREATE INDEX playback ON ZMTEPISODE(ZLASTDATEPLAYED);
        CREATE INDEX saved ON ZMTEPISODE(ZLASTBOOKMARKEDDATE);
        CREATE INDEX track ON ZMTEPISODE(ZSTORETRACKID);
        CREATE TABLE ZMTMEDIAENCLOSURE(Z_PK INTEGER PRIMARY KEY, ZTRANSCRIPTIDENTIFIER TEXT);
        INSERT INTO ZMTPODCAST VALUES
          (1,'a','Daily',1,0),(2,'b','Science',2,0),(3,'c','Deleted',3,1);
        INSERT INTO ZMTEPISODE VALUES
          (1,'a','air','Clouds',23,603000001,41.9,1,603000004,1,0),
          (2,'a','water','Waves',24,603000002,11,0,NULL,NULL,0),
          (3,'a','wind','Breeze',25,NULL,0,1,603000002,NULL,0),
          (4,'a','snow','Snow',26,NULL,0,0,NULL,NULL,0),
          (5,'a','ice','Secret',27,603000005,15,1,603000007,NULL,1),
          (6,'b','air','Clouds',28,603000005,18,1,603000008,NULL,0),
          (7,'b','earth','Hidden phrase',29,603000006,3,0,NULL,NULL,0),
          (8,'a','heat','Unknown status',30,603000009,5,1,603000010,NULL,NULL);
        INSERT INTO ZMTMEDIAENCLOSURE VALUES (1,'chapter-one');
        """)
    }

    deinit { try? FileManager.default.removeItem(at: group) }

    func show(_ name: String = "Daily") async throws -> Set<String> {
      let shows = try await reader.resources()
      return [try #require(shows.first(where: { $0.title == name })).id]
    }
  }

  @Test
  func catalogContinuesBeyondOneWindowWithoutExpandingGrants() async throws {
    let library = try Library()
    defer { withExtendedLifetime(library) {} }
    let reader = library.reader
    let original = try await library.show()
    // A discarded row at the end of the first SQL window must still advance its cursor.
    try ReaderFixture.database(
      library.db,
      """
      WITH RECURSIVE n(i) AS (VALUES(4) UNION ALL SELECT i+1 FROM n WHERE i < 250)
      INSERT INTO ZMTPODCAST SELECT i,'extra-'||i,'Extra '||i,i,0 FROM n;
      INSERT INTO ZMTPODCAST VALUES
        (251,'invalid',' ',251,0),(252,'later','Later',252,0),(9000,'last','Last',9000,0);
      INSERT INTO ZMTEPISODE VALUES
        (10,'last','sea','Tides',40,603000012,5,0,NULL,NULL,0);
      """)
    let catalog = try await reader.resources()
    #expect(catalog.count == 251)
    let ids = Set(catalog.map(\.id))
    #expect(ids.count == 251)
    #expect(original.isSubset(of: ids))
    #expect(catalog.contains { $0.title == "Later" })
    let show = try #require(catalog.first { $0.title == "Last" })
    let allowed = ReaderFixture.request(.podcasts, ids: [show.id], fields: ["playback"], full: true)
    let page = try await reader.page(allowed)
    #expect(page.records.map(\.title) == ["Tides"])
    let key = try #require(page.records.first?.rawRecordKey)
    #expect(try await reader.read(rawRecordKey: key, request: allowed)?.title == "Tides")
    let other = ReaderFixture.request(.podcasts, ids: original, fields: ["playback"], full: true)
    #expect(try await reader.read(rawRecordKey: key, request: other) == nil)
    await #expect(throws: ReaderError.tooLarge) {
      try await reader.page(ReaderFixture.request(.podcasts, ids: ids, fields: ["playback"]))
    }
  }

  @Test
  func oversizedCatalogDoesNotReturnAPartialList() async throws {
    let library = try Library()
    defer { withExtendedLifetime(library) {} }
    try ReaderFixture.database(
      library.db,
      """
      WITH RECURSIVE n(i) AS (VALUES(4) UNION ALL SELECT i+1 FROM n WHERE i < 4002)
      INSERT INTO ZMTPODCAST SELECT i,'extra-'||i,'Extra '||i,i,0 FROM n;
      """)
    await #expect(throws: ReaderError.tooLarge) { _ = try await library.reader.resources() }
  }

}

extension PodcastsReaderTests {
  @Test
  func separateCategoriesAndShows() async throws {
    let library = try Library()
    defer { withExtendedLifetime(library) {} }
    let reader = library.reader
    let resources = try await reader.resources()
    #expect(resources.map(\.title) == ["Daily", "Science"])
    let ids = try await library.show()
    let playback = ReaderFixture.request(.podcasts, ids: ids, fields: ["playback"])
    let played = try await reader.page(playback)
    #expect(played.records.map(\.title) == ["Waves", "Clouds"])
    guard let record = played.records.last,
      case .podcasts(let show, let when, let position, let saved, let queue, let text) = record
        .payload
    else {
      Issue.record("Missing played episode")
      return
    }
    #expect(show == "Daily")
    #expect(when == MCPDateFormatting.iso8601UTC(Date(timeIntervalSinceReferenceDate: 603_000_001)))
    #expect(position == 41)
    #expect(saved == nil && queue == nil && text == nil)
    #expect(!record.snippet.contains("Saved"))
    let bookmarked = try await reader.page(
      ReaderFixture.request(.podcasts, ids: ids, fields: ["saved", "queue"]))
    #expect(bookmarked.records.map(\.title) == ["Clouds", "Breeze"])
    for item in bookmarked.records {
      guard case .podcasts(_, nil, nil, true?, nil, nil) = item.payload
      else {
        Issue.record("Unapproved field in saved result")
        return
      }
    }
    for query in ["Hidden phrase", "Secret", "Saved", "Unknown status"] {
      let page = try await reader.page(
        ReaderFixture.request(.podcasts, ids: ids, fields: ["playback"], query: query))
      #expect(page.records.isEmpty)
    }
    await #expect(throws: ReaderError.unsupported) {
      try await reader.page(ReaderFixture.request(.podcasts, ids: ids, fields: ["queue"]))
    }
    let key = record.rawRecordKey
    #expect(try await reader.read(rawRecordKey: key, request: playback) == nil)
    let other = try await library.show("Science")
    let wrong = ReaderFixture.request(.podcasts, ids: other, fields: ["playback"], full: true)
    #expect(try await reader.read(rawRecordKey: key, request: wrong) == nil)
  }

  @Test
  func seekAndRecheck() async throws {
    let library = try Library()
    defer { withExtendedLifetime(library) {} }
    let reader = library.reader
    let ids = try await library.show()
    let fields: Set<String> = ["playback", "saved"]
    let page = try await reader.page(
      ReaderFixture.request(.podcasts, ids: ids, fields: fields, limit: 2))
    #expect(page.records.map(\.title) == ["Clouds", "Breeze"])
    let cursor = try #require(page.nextCursor)
    let more = ReaderFixture.request(
      .podcasts, ids: ids, fields: fields, cursor: cursor, snapshot: page.snapshot)
    await #expect(throws: MCPErrorPayload.cursorInvalid()) {
      try await reader.page(
        ReaderFixture.request(.podcasts, ids: ids, fields: fields, cursor: cursor))
    }
    let next = try await reader.page(more)
    #expect(next.records.map(\.title) == ["Waves"])
    #expect(next.nextCursor == nil)
    let oldKey = try #require(page.records.first?.rawRecordKey)
    try ReaderFixture.database(library.db, "UPDATE ZMTEPISODE SET ZISDELETED = 1 WHERE Z_PK = 1;")
    await #expect(throws: MCPErrorPayload.cursorInvalid()) { try await reader.page(more) }
    let full = ReaderFixture.request(.podcasts, ids: ids, fields: fields, full: true)
    #expect(try await reader.read(rawRecordKey: oldKey, request: full) == nil)
    try ReaderFixture.database(library.db, "UPDATE ZMTPODCAST SET ZUUID = 'other' WHERE Z_PK = 1;")
    #expect(try await reader.page(full).records.isEmpty)
    try ReaderFixture.database(
      library.db,
      """
      UPDATE ZMTPODCAST SET ZUUID = 'a' WHERE Z_PK = 1;
      UPDATE Z_METADATA SET Z_UUID = '1B4032FA-D183-4216-9363-13281DB1633C';
      """)
    #expect(try await reader.page(full).records.isEmpty)
  }

  @Test
  func transcriptRequiresSeparateConsentAndUnambiguousEnclosure() async throws {
    let library = try Library()
    defer { withExtendedLifetime(library) {} }
    let ids = try await library.show()
    let reader = library.reader
    let fields: Set<String> = ["playback", "transcripts"]
    let full = ReaderFixture.request(.podcasts, ids: ids, fields: fields, full: true)
    let page = try await reader.page(full)
    let key = try #require(page.records.last?.rawRecordKey)
    func transcript(_ request: MCPScopedReadRequest) async throws -> String? {
      let detail = try await reader.read(rawRecordKey: key, request: request)
      let record = try #require(detail)
      guard case .podcasts(_, _, _, _, _, let text) = record.payload else {
        Issue.record("Missing podcast detail")
        return nil
      }
      return text
    }
    #expect(try await transcript(full) == nil)
    try Self.xml("<p><span>Ocean</span> <span>currents</span></p>").write(to: library.file)
    #expect(try await transcript(full)?.contains("Ocean currents") == true)
    let noTranscript = ReaderFixture.request(.podcasts, ids: ids, fields: ["playback"], full: true)
    #expect(try await transcript(noTranscript) == nil)
    let search = ReaderFixture.request(.podcasts, ids: ids, fields: fields, query: "Ocean")
    #expect(try await reader.page(search).records.isEmpty)
    for id in [0, -1, 1] {
      try ReaderFixture.database(
        library.db,
        """
        UPDATE ZMTEPISODE SET ZCURRENTMEDIAENCLOSURE=\(id) WHERE Z_PK=1;
        UPDATE ZMTMEDIAENCLOSURE SET Z_PK=\(id);
        """)
      let text = try await transcript(full)
      #expect(text == (id == 1 ? "Ocean currents" : nil))
    }
    try ReaderFixture.database(library.db, "UPDATE ZMTEPISODE SET ZSTORETRACKID=23 WHERE Z_PK=6;")
    #expect(try await transcript(full) == nil)
  }

  @Test
  func searchContinuesPastBoundedWindow() async throws {
    let library = try Library()
    defer { withExtendedLifetime(library) {} }
    try ReaderFixture.database(
      library.db,
      """
      WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i < 250)
      INSERT INTO ZMTEPISODE
        SELECT i+100, 'a', 'extra'||i, 'Lake', 100+i, 603000012, 1, 0, NULL, NULL, 0 FROM n;
      """)
    let ids = try await library.show()
    let request = ReaderFixture.request(.podcasts, ids: ids, fields: ["playback"], query: "Waves")
    let first = try await library.reader.page(request)
    #expect(first.records.isEmpty)
    let cursor = try #require(first.nextCursor)
    let next = try await library.reader.page(
      ReaderFixture.request(
        .podcasts, ids: ids, fields: ["playback"], query: "Waves",
        cursor: cursor, snapshot: first.snapshot))
    #expect(next.records.map(\.title) == ["Waves"])
    #expect(next.nextCursor == nil)
  }

  @Test
  func skewedActivitiesStopAtTheSharedWindow() async throws {
    let library = try Library()
    defer { withExtendedLifetime(library) {} }
    try ReaderFixture.database(
      library.db,
      """
      WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i < 50000)
      INSERT INTO ZMTEPISODE
        SELECT i+100,'a','skew-'||i,'EpisodeN'||i,100+i,610000000+i,55,1,610000003+i,NULL,0
        FROM n;
      """)
    let ids = try await library.show()
    let fields: Set<String> = ["playback", "saved"]
    let request = ReaderFixture.request(.podcasts, ids: ids, fields: fields, query: "EpisodeN49850")
    let first = try await library.reader.page(request)
    // The first 250 activities include older copies. A query that filters duplicates
    // before LIMIT would walk the full playback index and match this title too early.
    #expect(first.records.isEmpty)
    let cursor = try #require(first.nextCursor)
    let next = try await library.reader.page(
      ReaderFixture.request(
        .podcasts, ids: ids, fields: fields, query: request.query,
        cursor: cursor, snapshot: first.snapshot))
    #expect(next.records.map(\.title) == ["EpisodeN49850"])
    #expect(next.records.first?.timestamp == Date(timeIntervalSinceReferenceDate: 610_049_853))
  }

  @Test
  func duplicateOnlyWindowsAndTiesPreserveEveryEligibleEpisode() async throws {
    let library = try Library()
    defer { withExtendedLifetime(library) {} }
    try ReaderFixture.database(
      library.db,
      """
      WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i < 250)
      INSERT INTO ZMTEPISODE
        SELECT i+100,'a','overlap-'||i,'EpisodeN'||i,100+i,
          CASE WHEN i%2=0 THEN 620000000 ELSE 610000000 END,4,1,
          CASE WHEN i%2=0 THEN 610000000 ELSE 620000000 END,NULL,0
        FROM n;
      INSERT INTO ZMTEPISODE VALUES
        (500,'a','tie','Tie',500,605000000,3,1,605000000,NULL,0);
      """)
    let ids = try await library.show()
    let fields: Set<String> = ["playback", "saved"]
    var cursor: String?
    var snapshot: String?
    var titles: [String] = []
    var cursors: Set<String> = []
    var emptyPages = 0
    repeat {
      let page = try await library.reader.page(
        ReaderFixture.request(
          .podcasts, ids: ids, fields: fields, cursor: cursor,
          snapshot: snapshot, limit: 25))
      if page.records.isEmpty { emptyPages += 1 }
      titles += page.records.map(\.title)
      cursor = page.nextCursor
      snapshot = page.snapshot
      if let cursor {
        let advanced = cursors.insert(cursor).inserted
        _ = try #require(advanced && cursors.count < 15)
      }
    } while cursor != nil
    #expect(emptyPages == 1)
    let expected = (1...250).reversed().map { "EpisodeN\($0)" }
    #expect(titles == expected + ["Tie", "Clouds", "Breeze", "Waves"])
  }

  @Test
  func unsupportedLayoutsAreClosed() async throws {
    let library = try Library()
    defer { withExtendedLifetime(library) {} }
    let ids = try await library.show()
    let reader = library.reader
    try ReaderFixture.database(library.db, "PRAGMA user_version = 89;")
    await #expect(throws: ReaderError.unsupported) { try await reader.resources() }
    try ReaderFixture.database(library.db, "PRAGMA user_version = 0; DROP INDEX playback;")
    await #expect(throws: ReaderError.unsupported) {
      try await reader.page(ReaderFixture.request(.podcasts, ids: ids, fields: ["playback"]))
    }
    try ReaderFixture.database(
      library.db, "ALTER TABLE ZMTEPISODE ADD COLUMN ZNEWLOCKSTATE INTEGER;")
    await #expect(throws: ReaderError.unsupported) { try await reader.resources() }
  }

  static func xml(_ cues: String) -> Data {
    Data(
      """
      <?xml version="1.0" encoding="UTF-8"?>
      <tt xmlns="http://www.w3.org/ns/ttml"><head><metadata>Ignored</metadata></head>
      <body><div>\(cues)</div></body></tt>
      """.utf8)
  }

  @Test
  func hostileAndBoundedTTML() {
    let good = Self.xml("<p>Spring</p><p>tides</p>")
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    let text = PodcastsTTML.text(good, deadline: deadline)
    #expect(text?.text.contains("Spring tides") == true)
    #expect(text?.text.contains("Ignored") == false)
    #expect(PodcastsTTML.text(good, deadline: .now) == nil)
    let long = Self.xml("<p>" + String(repeating: "é ", count: 15_000) + "</p>")
    let excerpt = PodcastsTTML.text(long, deadline: deadline)
    #expect(excerpt?.truncated == true)
    #expect(excerpt?.text.utf8.count == 24_576)
    let doctype = "<!DOCTYPE tt [<!ENTITY x SYSTEM 'file:///nonexistent'>]>"
    let hostile = doctype + "<tt xmlns='http://www.w3.org/ns/ttml'><body><p>&x;</p></body></tt>"
    for bad in [
      Data(hostile.utf8), hostile.data(using: .utf16LittleEndian) ?? Data(),
      Self.xml("<p>Verification code 392854</p>"), Self.xml("<p>partial"),
      Self.xml("<script>untrusted</script>"),
      Self.xml(String(repeating: "<p>text</p>", count: 2001)),
      Data(repeating: 32, count: PodcastsTTML.maxBytes + 1),
    ] {
      #expect(PodcastsTTML.text(bad, deadline: deadline) == nil)
    }
  }
}
