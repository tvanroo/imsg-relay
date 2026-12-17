import Foundation
import SQLite3
import Testing

@testable import RelayReadModel

extension PodcastsReaderTests {
  @Test
  func discoveryRequiresAnEligibleSelectedShowAndSupportedActivity() async throws {
    let library = try Library()
    defer { withExtendedLifetime(library) {} }
    let reader = library.reader
    let daily = try await library.show()
    let science = try await library.show("Science")
    func status(_ ids: Set<String>, _ fields: Set<String>) async -> TCCAuthorizationStatus {
      let request = ReaderFixture.request(.podcasts, ids: ids, fields: fields, full: true)
      return await reader.status(for: request.selection)
    }
    #expect(await status(daily, ["playback", "transcripts"]) == .authorized)
    let expired = await MCPReadBudget.$deadline.withValue(.now) {
      await status(daily, ["playback"])
    }
    #expect(expired == .restricted)
    #expect(await status(daily, ["queue"]) == .restricted)
    #expect(await status([], ["saved"]) == .restricted)
    try ReaderFixture.database(library.db, "UPDATE ZMTPODCAST SET ZISDELETED=1 WHERE Z_PK=1;")
    #expect(await status(daily, ["playback"]) == .restricted)
    #expect(await status(daily.union(science), ["playback"]) == .authorized)
    try ReaderFixture.database(library.db, "DROP INDEX saved;")
    #expect(await status(science, ["saved"]) == .restricted)
    #expect(await status(science, ["playback"]) == .authorized)
    try ReaderFixture.database(
      library.db, "UPDATE Z_METADATA SET Z_UUID='F50BC206-B030-4F26-8A4E-19DED884F06D';")
    #expect(await status(science, ["playback"]) == .restricted)
    try ReaderFixture.database(library.db, "PRAGMA user_version=89;")
    #expect(await reader.status() == .restricted)
  }

  @Test
  func ambiguousEnclosureWithOneHiddenRecordWithholdsOnlyTranscript() async throws {
    let library = try Library()
    defer { withExtendedLifetime(library) {} }
    let ids = try await library.show()
    try Self.xml("<p>Ocean currents</p>").write(to: library.file)
    try ReaderFixture.database(
      library.db,
      """
      ALTER TABLE ZMTMEDIAENCLOSURE RENAME TO OLD;
      CREATE TABLE ZMTMEDIAENCLOSURE(Z_PK INTEGER, ZTRANSCRIPTIDENTIFIER TEXT, ZISHIDDEN INTEGER);
      INSERT INTO ZMTMEDIAENCLOSURE VALUES (1,'chapter-one',0),(1,'other',1);
      """)
    let request = ReaderFixture.request(
      .podcasts, ids: ids, fields: ["playback", "transcripts"], full: true)
    let page = try await library.reader.page(request)
    let key = try #require(page.records.last?.rawRecordKey)
    let read = try await library.reader.read(rawRecordKey: key, request: request)
    let detail = try #require(read)
    #expect(detail.title == "Clouds")
    guard case .podcasts(_, _, _, _, _, let transcript) = detail.payload else {
      Issue.record("Missing episode")
      return
    }
    #expect(transcript == nil)
  }

  @Test
  func mismatchedEpisodeIdentityLayoutIsUnavailable() async throws {
    let library = try Library()
    defer { withExtendedLifetime(library) {} }
    try ReaderFixture.database(
      library.db,
      """
      ALTER TABLE ZMTEPISODE RENAME TO OLD;
      CREATE TABLE ZMTEPISODE AS SELECT * FROM OLD;
      INSERT INTO ZMTEPISODE SELECT * FROM OLD WHERE Z_PK=1;
      """)
    await #expect(throws: ReaderError.unsupported) { try await library.reader.resources() }
  }
}

extension PodcastsReaderTests {
  @Test
  func assistantDiscoveryTracksSelectedShowsAndTemporaryLocks() async throws {
    let library = try Library()
    defer { withExtendedLifetime(library) {} }
    let readers: [MCPSource: any MCPScopedSourceReading] = [.podcasts: library.reader]
    let checker = LiveTCCAuthorizationChecker(scopedReaders: readers)
    let policy = MCPPolicyStore(fileURL: library.group.appendingPathComponent("policy.json"))
    let token = UUID().uuidString
    let local = MCPCallerKind.localAssistant(id: token, catalogRevision: .expanded)
    let remote = MCPCallerKind.remote(
      grantID: "grant", approvedSources: [.podcasts], previewAllowed: false,
      deviceID: "mac", contentSources: [], catalogRevision: .expanded, grantRevision: 1)
    try policy.update {
      $0.local = [.podcasts]
      $0.remote = [.podcasts]
    }
    let daily = MCPResourceSelection(resourceIDs: try await library.show(), fields: ["playback"])
    let science = MCPResourceSelection(
      resourceIDs: try await library.show("Science"), fields: ["saved"])
    try policy.setSelections([.podcasts: daily], for: .local(token: token))
    try policy.setSelections(
      [.podcasts: science], for: .remote(deviceID: "mac", grantID: "grant"), grantRevision: 1)
    let service = LiveReadModelService(
      policyStore: policy, tccChecker: checker, fixtureBackend: InMemoryFixtureReadBackend(),
      scopedReaders: readers)
    let checks = MCPAuthorizationChecks()
    let available = try await MCPReadBudget.$checks.withValue(checks) {
      try await service.listSources(caller: local)
    }
    #expect(available.map(\.source) == [.podcasts])
    #expect(try await service.listSources(caller: remote).map(\.source) == [.podcasts])
    var writer: OpaquePointer?
    try #require(sqlite3_open(library.db.path, &writer) == SQLITE_OK)
    defer { sqlite3_close(writer) }
    try #require(sqlite3_exec(writer, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK)
    #expect(try await service.listSources(caller: local).isEmpty)
    await #expect(throws: MCPErrorPayload.serviceUnavailable()) { try await checks.verify() }
    try #require(sqlite3_exec(writer, "ROLLBACK", nil, nil, nil) == SQLITE_OK)
    try await checks.verify()
    try ReaderFixture.database(library.db, "UPDATE ZMTPODCAST SET ZISDELETED=1 WHERE Z_PK=1;")
    await #expect(throws: MCPErrorPayload.tccRequired()) { try await checks.verify() }
    #expect(try await service.listSources(caller: local).isEmpty)
    #expect(try await service.listSources(caller: remote).map(\.source) == [.podcasts])
  }
}
