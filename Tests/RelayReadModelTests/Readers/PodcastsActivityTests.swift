import Foundation
import Testing

@testable import RelayReadModel

extension PodcastsReaderTests {
  // Only declare the relationships, flags and index order exercised by these reads.
  // No system library, model file or user history is needed.
  private func activityLibrary() throws -> Library {
    let library = try Library()
    try ReaderFixture.database(
      library.db,
      """
      DROP INDEX saved;
      CREATE INDEX byBookmark ON ZMTEPISODE(ZISBOOKMARKED, ZISDELETED);
      ALTER TABLE ZMTPODCAST ADD COLUMN ZHIDDEN INTEGER DEFAULT 0;
      ALTER TABLE ZMTPODCAST ADD COLUMN ZISHIDDENORIMPLICITLYFOLLOWED INTEGER DEFAULT 0;
      ALTER TABLE ZMTPODCAST ADD COLUMN ZDELETEPLAYEDEPISODES INTEGER DEFAULT 1;
      ALTER TABLE ZMTEPISODE ADD COLUMN ZPODCAST INTEGER;
      UPDATE ZMTEPISODE SET ZPODCAST = CASE WHEN ZPODCASTUUID='a' THEN 1 ELSE 2 END;
      ALTER TABLE ZMTEPISODE ADD COLUMN ZVISIBLE INTEGER DEFAULT 1;
      ALTER TABLE ZMTEPISODE ADD COLUMN ZISHIDDEN INTEGER DEFAULT 0;
      ALTER TABLE ZMTEPISODE ADD COLUMN ZUSERDELETED INTEGER DEFAULT 0;
      ALTER TABLE ZMTEPISODE ADD COLUMN ZFEEDDELETED INTEGER DEFAULT 0;
      ALTER TABLE ZMTEPISODE ADD COLUMN ZLASTCACHEDELETEPURGE TIMESTAMP DEFAULT 600000000;
      ALTER TABLE ZMTEPISODE ADD COLUMN ZUPNEXTADDEDDATE TIMESTAMP DEFAULT 600000001;
      ALTER TABLE ZMTMEDIAENCLOSURE ADD COLUMN ZEPISODE INTEGER DEFAULT 1;
      """)
    return library
  }

  @Test func savedFlagIndexPreservesActivityOrderingAndScope() async throws {
    let library = try activityLibrary()
    defer { withExtendedLifetime(library) {} }
    let ids = try await library.show()
    let fields: Set<String> = ["saved", "playback"]
    let first = try await library.reader.page(
      ReaderFixture.request(.podcasts, ids: ids, fields: fields, limit: 1))
    #expect(first.records.map(\.title) == ["Clouds"])
    let cursor = try #require(first.nextCursor)
    let rest = try await library.reader.page(
      ReaderFixture.request(
        .podcasts, ids: ids, fields: fields, cursor: cursor, snapshot: first.snapshot))
    #expect(rest.records.map(\.title) == ["Breeze", "Waves"])
    let saved = try await library.reader.page(
      ReaderFixture.request(.podcasts, ids: ids, fields: ["saved", "queue"], full: true))
    #expect(saved.records.map(\.title) == ["Clouds", "Breeze"])
    for item in saved.records {
      guard case .podcasts(_, nil, nil, true?, nil, nil) = item.payload else {
        Issue.record("Saved-state consent must not imply playback or a queue position")
        return
      }
    }
    try ReaderFixture.database(library.db, "DROP INDEX byBookmark;")
    await #expect(throws: ReaderError.unsupported) {
      try await library.reader.page(ReaderFixture.request(.podcasts, ids: ids, fields: ["saved"]))
    }
  }

  @Test func protectedAndMislinkedEpisodesNeverMatchOrResolveByID() async throws {
    let library = try Library()
    defer { withExtendedLifetime(library) {} }
    let ids = try await library.show()
    let request = ReaderFixture.request(
      .podcasts, ids: ids, fields: ["playback", "saved"], full: true, query: "Clouds")
    let page = try await library.reader.page(request)
    let key = try #require(page.records.first?.rawRecordKey)
    try ReaderFixture.database(
      library.db,
      """
      ALTER TABLE ZMTEPISODE ADD COLUMN ZPODCAST INTEGER DEFAULT 1;
      ALTER TABLE ZMTEPISODE ADD COLUMN ZVISIBLE INTEGER DEFAULT 1;
      ALTER TABLE ZMTEPISODE ADD COLUMN ZFEEDDELETED INTEGER DEFAULT 0;
      ALTER TABLE ZMTEPISODE ADD COLUMN ZUSERDELETED INTEGER DEFAULT 0;
      """)
    for invalid in [
      "ZPODCAST=2", "ZPODCAST=NULL", "ZVISIBLE=0", "ZVISIBLE=NULL", "ZVISIBLE=2",
      "ZUSERDELETED=1", "ZUSERDELETED=NULL", "ZFEEDDELETED=1", "ZFEEDDELETED=NULL",
    ] {
      try ReaderFixture.database(
        library.db, "UPDATE ZMTEPISODE SET \(invalid) WHERE Z_PK=1;")
      let search = try await library.reader.page(request)
      #expect(search.records.isEmpty)
      #expect(try await library.reader.read(rawRecordKey: key, request: request) == nil)
      try ReaderFixture.database(
        library.db,
        """
        UPDATE ZMTEPISODE SET ZVISIBLE=1,ZPODCAST=1,ZFEEDDELETED=0,ZUSERDELETED=0 WHERE Z_PK=1;
        """)
    }
    #expect(try await library.reader.read(rawRecordKey: key, request: request)?.title == "Clouds")
  }

  @Test func reverseEnclosureMustAgreeBeforeReturningTranscript() async throws {
    let library = try Library()
    defer { withExtendedLifetime(library) {} }
    let ids = try await library.show()
    try Self.xml("<p>Visible cue</p>").write(to: library.file)
    try ReaderFixture.database(
      library.db, "ALTER TABLE ZMTMEDIAENCLOSURE ADD COLUMN ZEPISODE INTEGER DEFAULT 1;")
    let request = ReaderFixture.request(
      .podcasts, ids: ids, fields: ["playback", "transcripts"], full: true)
    let page = try await library.reader.page(request)
    let key = try #require(page.records.last?.rawRecordKey)
    for link in ["1", "2", "NULL"] {
      try ReaderFixture.database(library.db, "UPDATE ZMTMEDIAENCLOSURE SET ZEPISODE=\(link);")
      let read = try await library.reader.read(rawRecordKey: key, request: request)
      let detail = try #require(read)
      guard case .podcasts(_, _, _, _, _, let transcript) = detail.payload else {
        Issue.record("Missing Podcast payload")
        return
      }
      #expect(transcript == (link == "1" ? "Visible cue" : nil))
    }
  }

  @Test func ambiguousShowVisibilityIsExcludedAndUnknownRestrictionsStayClosed() async throws {
    let library = try activityLibrary()
    defer { withExtendedLifetime(library) {} }
    try ReaderFixture.database(
      library.db, "UPDATE ZMTPODCAST SET ZISHIDDENORIMPLICITLYFOLLOWED=NULL WHERE Z_PK=1;")
    #expect(try await library.reader.resources().map(\.title) == ["Science"])
    try ReaderFixture.database(
      library.db, "ALTER TABLE ZMTEPISODE ADD COLUMN ZUNKNOWNDELETIONFLAG INTEGER;")
    await #expect(throws: ReaderError.unsupported) { try await library.reader.resources() }
  }

  @Test func savedWindowCountsOnlyVisibleBookmarksInApprovedShows() async throws {
    let library = try activityLibrary()
    defer { withExtendedLifetime(library) {} }
    let ids = try await library.show()
    // There are two eligible bookmarks in the seed. Add 8,190, an unselected
    // show, a hidden item and an unbookmarked item with a stale bookmark date.
    try ReaderFixture.database(
      library.db,
      """
      WITH RECURSIVE numbers(n) AS (
        VALUES(1) UNION ALL SELECT n + 1 FROM numbers WHERE n < 8193
      )
      INSERT INTO ZMTEPISODE(
        Z_PK, ZPODCASTUUID, ZPODCAST, ZTITLE, ZGUID, ZSTORETRACKID, ZISDELETED, ZISHIDDEN,
        ZISBOOKMARKED, ZLASTBOOKMARKEDDATE)
      SELECT n+100, CASE WHEN n=8191 THEN 'b' ELSE 'a' END, CASE WHEN n=8191 THEN 2 ELSE 1 END,
        'Clouds part' || n, 'g' || n, n+100, 0, n=8192, n<>8193, 604000000+n FROM numbers;
      """)
    let request = ReaderFixture.request(.podcasts, ids: ids, fields: ["saved"], full: true)
    let page = try await library.reader.page(request)
    let first = try #require(page.records.first)
    #expect(first.title == "Clouds part8190")
    #expect(page.records.count == 10)
    try ReaderFixture.database(library.db, "UPDATE ZMTEPISODE SET ZISHIDDEN=0 WHERE Z_PK=8292;")
    await #expect(throws: MCPErrorPayload.resultTooLarge()) {
      try await library.reader.page(request)
    }
    let playback = ReaderFixture.request(.podcasts, ids: ids, fields: ["playback"])
    #expect(try await library.reader.page(playback).records.map(\.title) == ["Waves", "Clouds"])
    let detail = try await library.reader.read(rawRecordKey: first.rawRecordKey, request: request)
    #expect(detail?.title == first.title)
  }

  @Test func savedOnlySearchAndContinuationUseTheBookmarkDate() async throws {
    let library = try activityLibrary()
    defer { withExtendedLifetime(library) {} }
    let ids = try await library.show()
    try ReaderFixture.database(
      library.db,
      """
      UPDATE ZMTEPISODE SET ZLASTDATEPLAYED=705000000 WHERE Z_PK=1;
      UPDATE ZMTEPISODE SET ZLASTBOOKMARKEDDATE=603000004 WHERE Z_PK=3;
      """)
    let first = try await library.reader.page(
      ReaderFixture.request(.podcasts, ids: ids, fields: ["saved"], limit: 1))
    #expect(first.records.map(\.title) == ["Breeze"])
    let next = try #require(first.nextCursor)
    let second = try await library.reader.page(
      ReaderFixture.request(
        .podcasts, ids: ids, fields: ["saved"], cursor: next, snapshot: first.snapshot, limit: 1))
    #expect(second.records.map(\.title) == ["Clouds"])
    #expect(second.nextCursor == nil)
    #expect(second.records.first?.timestamp == first.records.first?.timestamp)
  }
}
