import Foundation
import Testing

@testable import RelayReadModel

@Suite("Call history reader")
struct CallHistoryReaderTests {
  private let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
    .appendingPathComponent("call-history-\(UUID().uuidString)", isDirectory: true)
  private var url: URL { directory.appendingPathComponent("CallHistory.storedata") }
  private static let incoming = "00000000-0000-4000-A000-000000000001"

  private func seed() throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try ReaderFixture.database(
      url,
      """
      CREATE TABLE ZCALLRECORD(
        Z_PK INTEGER PRIMARY KEY, ZDATE TIMESTAMP, ZUNIQUE_ID TEXT, ZADDRESS TEXT,
        ZSERVICE_PROVIDER TEXT, ZCALLTYPE INTEGER, ZORIGINATED INTEGER,
        ZANSWERED INTEGER, ZDURATION FLOAT, ZHASMESSAGE INTEGER DEFAULT 1,
        ZCOMMUNICATIONTRUSTSCORE INTEGER DEFAULT 4, ZWASEMERGENCYCALL INTEGER DEFAULT 0,
        ZNUMBER_AVAILABILITY INTEGER DEFAULT 0, ZPARTICIPANTGROUPUUID BLOB,
        ZISDELETED INTEGER DEFAULT 0, ZISSENSITIVE INTEGER DEFAULT 0,
        ZNAME TEXT DEFAULT 'Unapproved cached name');
      CREATE INDEX dates ON ZCALLRECORD (ZDATE);
      CREATE INDEX calls ON ZCALLRECORD (ZUNIQUE_ID);
      INSERT INTO ZCALLRECORD (Z_PK,ZDATE,ZUNIQUE_ID,ZADDRESS,ZSERVICE_PROVIDER,ZCALLTYPE,ZORIGINATED,ZANSWERED,ZDURATION)
      VALUES
        (1,750000000.25,'\(Self.incoming)','+12025550101','com.apple.Telephony',1,0,0,0),
        (2,750000000.25,'00000000-0000-4000-A000-000000000002','+12025550101','com.apple.Telephony',1,0,1,0),
        (3,750000001,'00000000-0000-4000-A000-000000000003','+12025550102','com.apple.Telephony',1,1,0,32.8),
        (4,750000002,'00000000-0000-4000-A000-000000000004','person@example.invalid','com.apple.FaceTime',16,0,1,15),
        (5,750000003,'00000000-0000-4000-A000-000000000005','+12025550103','com.example.CallKit',1,0,1,7);
      """)
  }

  @Test func scopeAndHandlePrivacy() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    try seed()
    let reader = CallHistoryReader(
      url: url,
      contacts: .init(
        authorized: { true }, matches: { _ in ["Approved caller"] }))
    let resources = try await reader.resources()
    #expect(resources.map(\.id) == ["phone", "facetime"])
    let incoming = ReaderFixture.request(.callHistory, ids: ["phone"], fields: ["incoming"])
    let page = try await reader.page(incoming)
    #expect(page.records.count == 2)
    #expect(page.records.allSatisfy { $0.title == "Phone · •••01" && !$0.hasPreview })
    #expect(page.records.first?.snippet.contains("answered elsewhere") == true)
    #expect(page.records.last?.snippet.contains("missed") == true)
    #expect(page.records.last?.timestamp == Date(timeIntervalSinceReferenceDate: 750000000.25))
    let first = try #require(page.records.first)
    await #expect(throws: MCPErrorPayload.sourceDenied()) {
      _ = try await reader.read(rawRecordKey: first.rawRecordKey, request: incoming)
    }
    for query in ["Approved", "Unapproved", "1202555", "example.invalid"] {
      let result = try await reader.page(
        ReaderFixture.request(
          .callHistory, ids: ["phone"], fields: ["incoming"], query: query))
      #expect(result.records.isEmpty)
    }
    let facetime = ReaderFixture.request(
      .callHistory, ids: ["facetime"], fields: ["incoming"], full: true)
    let calls = try await reader.page(facetime)
    #expect(calls.records.map(\.resourceID) == ["facetime"])
    #expect(calls.records.first?.title == "FaceTime · Private address")
    let hidden = try await reader.read(rawRecordKey: first.rawRecordKey, request: facetime)
    #expect(hidden == nil)
    let outgoing = ReaderFixture.request(
      .callHistory, ids: ["phone"], fields: ["outgoing"], full: true)
    let sent = try await reader.page(outgoing)
    #expect(sent.records.count == 1)
    #expect(sent.records.first?.snippet == "outgoing · connected · 32s")
    let wrongDirection = try await reader.read(rawRecordKey: first.rawRecordKey, request: outgoing)
    #expect(wrongDirection == nil)
  }

  @Test func contactConsentAmbiguityAndRevocation() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    try seed()
    let request = ReaderFixture.request(
      .callHistory, ids: ["phone"], fields: ["incoming"], query: "Avery", contacts: true)
    let lookups = Counter()
    let reader = CallHistoryReader(
      url: url,
      contacts: .init(
        authorized: { true },
        matches: { _ in
          _ = lookups.increment()
          return ["Avery"]
        }))
    let result = try await reader.page(request)
    #expect(result.records.count == 2)
    #expect(lookups.value == 1)
    for resolver in [
      CallHistoryContacts(authorized: { false }, matches: { _ in ["Avery"] }),
      CallHistoryContacts(authorized: { true }, matches: { _ in ["Avery", "Another"] }),
      CallHistoryContacts(
        authorized: { true }, matches: { _ in ["Avery verification code 123456"] }),
    ] {
      let hidden = try await CallHistoryReader(url: url, contacts: resolver).page(request)
      #expect(hidden.records.isEmpty)
    }
    let consent = Counter()
    let pending = MCPAuthorizationChecks()
    let queued = CallHistoryReader(
      url: url, contacts: .init(authorized: { consent.value == 0 }, matches: { _ in ["Avery"] }))
    let page = try await MCPReadBudget.$checks.withValue(pending) { try await queued.page(request) }
    #expect(page.records.count == 2)
    try await pending.verify()
    _ = consent.increment()
    await #expect(throws: MCPErrorPayload.serviceUnavailable()) { try await pending.verify() }

    let checks = Counter()
    let revoked = CallHistoryReader(
      url: url,
      contacts: .init(
        authorized: { checks.increment() <= 2 }, matches: { _ in ["Avery"] }))
    await #expect(throws: MCPErrorPayload.consentChanged()) {
      _ = try await revoked.page(request)
    }
  }

  @Test func durationIsNotAnAnswerFlag() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    try seed()
    let reader = CallHistoryReader(url: url)
    let request = ReaderFixture.request(.callHistory, ids: ["phone"], fields: ["outgoing"])
    try ReaderFixture.database(url, "UPDATE ZCALLRECORD SET ZDURATION = 0 WHERE Z_PK = 3;")
    let cancelled = try await reader.page(request)
    #expect(cancelled.records.first?.snippet == "outgoing · cancelled · 0s")
    try ReaderFixture.database(url, "UPDATE ZCALLRECORD SET ZANSWERED = 1 WHERE Z_PK = 3;")
    let contradictory = try await reader.page(request)
    #expect(contradictory.records.first?.snippet == "outgoing · unknown · 0s")
    try ReaderFixture.database(
      url, "UPDATE ZCALLRECORD SET ZANSWERED = 0, ZDURATION = 0.5 WHERE Z_PK = 3;")
    let answered = try await reader.page(request)
    #expect(answered.records.first?.snippet == "outgoing · connected · 0s")
  }

  @Test func boundedSearchContinuesPastTheFirstWindow() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    try seed()
    let reader = CallHistoryReader(url: url)
    try ReaderFixture.database(
      url,
      """
      WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<251)
      INSERT INTO ZCALLRECORD (ZDATE,ZUNIQUE_ID,ZADDRESS,ZSERVICE_PROVIDER,ZCALLTYPE,ZORIGINATED,ZANSWERED,ZDURATION)
      SELECT 750000100,printf('00000000-0000-4000-A001-%012d',x),'+12025550104','com.apple.Telephony',1,0,1,10 FROM n;
      """)
    let first = try await reader.page(
      ReaderFixture.request(
        .callHistory, ids: ["phone"], fields: ["incoming"], query: "missed"))
    #expect(first.records.isEmpty)
    let cursor = try #require(first.nextCursor)
    let next = try await reader.page(
      ReaderFixture.request(
        .callHistory, ids: ["phone"], fields: ["incoming"], query: "missed",
        cursor: cursor, snapshot: first.snapshot))
    #expect(next.records.count == 1)
    #expect(next.nextCursor == nil)
  }

  @Test func seekAndSnapshot() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    try seed()
    let reader = CallHistoryReader(url: url)
    let first = try await reader.page(
      ReaderFixture.request(
        .callHistory, ids: ["phone"], fields: ["incoming"], limit: 1))
    let cursor = try #require(first.nextCursor)
    let next = ReaderFixture.request(
      .callHistory, ids: ["phone"], fields: ["incoming"], cursor: cursor,
      snapshot: first.snapshot, limit: 1)
    let second = try await reader.page(next)
    #expect(first.records.first?.rawRecordKey != second.records.first?.rawRecordKey)
    #expect(second.records.count == 1)
    #expect(second.nextCursor == nil)
    try ReaderFixture.database(url, "UPDATE ZCALLRECORD SET ZISDELETED = 1 WHERE Z_PK = 1;")
    await #expect(throws: MCPErrorPayload.cursorInvalid()) { _ = try await reader.page(next) }
  }

  @Test func rejectPrivateRowsAndUnknownLayouts() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    try seed()
    let reader = CallHistoryReader(url: url)
    let request = ReaderFixture.request(
      .callHistory, ids: ["phone", "facetime"], fields: ["incoming", "outgoing"])
    try ReaderFixture.database(
      url,
      """
      UPDATE ZCALLRECORD SET ZCOMMUNICATIONTRUSTSCORE = 0 WHERE Z_PK = 1;
      UPDATE ZCALLRECORD SET ZISDELETED = 1 WHERE Z_PK = 2;
      UPDATE ZCALLRECORD SET ZISSENSITIVE = 1 WHERE Z_PK = 3;
      UPDATE ZCALLRECORD SET ZWASEMERGENCYCALL = 1 WHERE Z_PK = 4;
      """)
    let page = try await reader.page(request)
    #expect(page.records.isEmpty)
    try ReaderFixture.database(url, "ALTER TABLE ZCALLRECORD ADD COLUMN ZPRIVATEFLAG INTEGER;")
    await #expect(throws: ReaderError.unsupported) { _ = try await reader.page(request) }
  }
}

// MARK: - Voicemail and reader availability

extension CallHistoryReaderTests {
  @Test func voicemailGatesIdentityAndDeletion() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    try seed()
    let identityReads = Counter()
    let transcriptReads = Counter()
    let voicemail = CallHistoryVoicemail(
      identities: { ids in
        _ = identityReads.increment()
        return ids.contains(Self.incoming) ? [Self.incoming: "fixture-active"] : [:]
      },
      text: { _, _ in
        _ = transcriptReads.increment()
        return "Apple transcript\nA marker in the recording"
      })
    let reader = CallHistoryReader(url: url, voicemail: voicemail)
    let metadata = ReaderFixture.request(
      .callHistory, ids: ["phone"], fields: ["incoming", "voicemail"])
    _ = try await reader.page(metadata)
    let callsOnly = ReaderFixture.request(
      .callHistory, ids: ["phone"], fields: ["incoming"], full: true)
    _ = try await reader.page(callsOnly)
    #expect(identityReads.value == 0)
    let request = ReaderFixture.request(
      .callHistory, ids: ["phone"], fields: ["incoming", "voicemail"], full: true)
    let page = try await reader.page(request)
    #expect(identityReads.value == 2)
    #expect(page.records.last?.snippet.contains("voicemail") == true)
    let hiddenLabel = try await reader.page(
      ReaderFixture.request(
        .callHistory, ids: ["phone"], fields: ["incoming", "voicemail"], query: "voicemail"))
    #expect(hiddenLabel.records.isEmpty)
    let visibleLabel = try await reader.page(
      ReaderFixture.request(
        .callHistory, ids: ["phone"], fields: ["incoming", "voicemail"], full: true,
        query: "voicemail"))
    #expect(visibleLabel.records.count == 1)
    #expect(transcriptReads.value == 0)
    let key = try #require(page.records.last?.rawRecordKey)
    let hidden = try await reader.read(rawRecordKey: key, request: callsOnly)
    #expect(hidden == nil)
    let result = try await reader.read(rawRecordKey: key, request: request)
    guard case .callHistory(_, _, _, _, _, let text)? = result?.payload else {
      Issue.record("Expected a call")
      return
    }
    #expect(text?.contains("marker") == true)
    #expect(transcriptReads.value == 1)
    let deleted = CallHistoryReader(url: url)
    let invalidated = try await deleted.read(rawRecordKey: key, request: request)
    #expect(invalidated == nil)
    let missing = try await deleted.page(request)
    #expect(missing.records.count == 2)

    let revoking = CallHistoryReader(
      url: url,
      voicemail: .init(
        identities: { _ in transcriptReads.value == 1 ? [Self.incoming: "fixture-active"] : [:] },
        text: { _, _ in
          _ = transcriptReads.increment()
          return "Hidden"
        }))
    let obsolete = try await revoking.read(rawRecordKey: key, request: request)
    #expect(obsolete == nil)
    let mixed = "aBcDEf12-3456-4080-90AB-000000000000"
    try ReaderFixture.database(
      url, "UPDATE ZCALLRECORD SET ZUNIQUE_ID='\(mixed.uppercased())' WHERE Z_PK=2;")
    try ReaderFixture.database(
      url, "UPDATE ZCALLRECORD SET ZUNIQUE_ID='\(mixed)',ZISDELETED=1 WHERE Z_PK=3;")
    let conflicts = try CallHistoryStore(url, deadline: .now.advanced(by: .seconds(1)))
      .unambiguous([mixed.uppercased(), Self.incoming])
    #expect(conflicts == [Self.incoming])
    try ReaderFixture.database(
      url, "UPDATE ZCALLRECORD SET ZUNIQUE_ID = '\(Self.incoming)' WHERE Z_PK = 2;")
    let ambiguous = try await reader.read(rawRecordKey: key, request: request)
    #expect(ambiguous == nil)
  }

  @Test func noIndexAndExpiredDeadline() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    try seed()
    let reader = CallHistoryReader(url: url)
    let request = ReaderFixture.request(.callHistory, ids: ["phone"], fields: ["outgoing"])
    let expired = MCPScopedReadRequest(
      source: .callHistory, selection: request.selection,
      deadline: .now.advanced(by: .milliseconds(-1)))
    await #expect(throws: MCPErrorPayload.self) { _ = try await reader.page(expired) }
    try ReaderFixture.database(url, "DROP INDEX dates;")
    await #expect(throws: ReaderError.unsupported) { _ = try await reader.page(request) }
  }

  #if os(macOS)
    @Test func verifiedAppleMessageLink() async throws {
      defer { try? FileManager.default.removeItem(at: directory) }
      try seed()
      let messagesURL = directory.appendingPathComponent("FaceTimeMessageStore-local.sqlitedb")
      try ReaderFixture.database(
        messagesURL,
        """
        CREATE TABLE ZSTOREDMESSAGE (
          Z_PK INTEGER PRIMARY KEY, ZDATECREATED TIMESTAMP, ZDURATION FLOAT, ZFILETYPE VARCHAR,
          ZRECORDUUID BLOB, ZCALLUUID BLOB, ZTRANSCRIPT BLOB, ZPROVIDER VARCHAR, ZMESSAGETYPE INTEGER,
          ZMAILBOXTYPE INTEGER, ZDATEDELETED TIMESTAMP, ZISSENSITIVE INTEGER, ZFROM VARCHAR);
        CREATE INDEX byCall ON ZSTOREDMESSAGE (ZCALLUUID);
        CREATE INDEX byRecord ON ZSTOREDMESSAGE (ZRECORDUUID);
        INSERT INTO ZSTOREDMESSAGE VALUES (
          1,750000030,15,'AMR',x'0000000000004000A0000000000000AB',x'0000000000004000A000000000000001',
          x'000102','com.apple.coretelephony',0,0,NULL,0,'+12025550101');
        """)
      let source = VoicemailSource(database: messagesURL)
      let reader = CallHistoryReader(
        url: url,
        voicemail: .init(
          identities: { try source.identities(callIDs: $0) },
          text: { id, expected in
            guard let message = try source.entry(callID: id), message.id == expected else {
              return nil
            }
            return message.appleText
          }))
      let request = ReaderFixture.request(
        .callHistory, ids: ["phone"], fields: ["incoming", "voicemail"], full: true,
        query: "voicemail")
      let page = try await reader.page(request)
      let key = try #require(page.records.first?.rawRecordKey)
      #expect(page.records.count == 1)
      let read = try await reader.read(rawRecordKey: key, request: request)
      guard case .callHistory(_, _, _, _, _, let text)? = read?.payload else {
        Issue.record("Expected readable metadata for malformed transcript")
        return
      }
      #expect(text == nil)
      try ReaderFixture.database(messagesURL, "UPDATE ZSTOREDMESSAGE SET ZDATEDELETED = 750000099;")
      let deleted = try await reader.read(rawRecordKey: key, request: request)
      #expect(deleted == nil)
      let after = try await reader.page(request)
      #expect(after.records.isEmpty)
    }
  #endif

  private final class Counter: @unchecked Sendable {
    private var count = 0
    private let lock = NSLock()

    var value: Int { lock.withLock { count } }

    func increment() -> Int {
      lock.withLock {
        count += 1
        return count
      }
    }
  }
}

#if os(macOS)
  extension CallHistoryReaderTests {
    @Test func queuedVoicemailChecksFollowOnlySuccessfulLookups() async throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      let voicemail = CallHistoryVoicemail.backed(by: fixture.source, transcripts: fixture.texts)
      let links = MCPAuthorizationChecks()
      let text = MCPAuthorizationChecks()
      let absent = MCPAuthorizationChecks()
      let ids = try MCPReadBudget.$checks.withValue(links) {
        try voicemail.identities([fixture.call])
      }
      #expect(ids[fixture.call] == fixture.id)
      let result = try MCPReadBudget.$checks.withValue(text) {
        try voicemail.text(fixture.call, fixture.id)
      }
      #expect(result?.contains("Synthetic Apple text") == true)
      try MCPReadBudget.$checks.withValue(absent) {
        let missing = try voicemail.identities([Self.incoming])
        let unrelated = try voicemail.text(fixture.call, "unrelated")
        #expect(missing.isEmpty)
        #expect(unrelated == nil)
      }
      try await links.verify()
      try await text.verify()
      try ReaderFixture.database(
        fixture.source.database, "UPDATE ZSTOREDMESSAGE SET ZISSENSITIVE=1")
      await #expect(throws: MCPErrorPayload.serviceUnavailable()) { try await links.verify() }
      await #expect(throws: MCPErrorPayload.serviceUnavailable()) { try await text.verify() }
      try await absent.verify()
      #expect(try voicemail.text(fixture.call, fixture.id) == nil)
    }

    @Test func queuedCallDetailExpiresWhenOnlyVoicemailIsDeleted() async throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      defer { try? FileManager.default.removeItem(at: directory) }
      try seed()
      try ReaderFixture.database(
        url, "UPDATE ZCALLRECORD SET ZUNIQUE_ID='\(fixture.call)' WHERE Z_PK=1")
      let reader = CallHistoryReader(
        url: url, voicemail: .backed(by: fixture.source, transcripts: fixture.texts))
      let request = ReaderFixture.request(
        .callHistory, ids: ["phone"], fields: ["incoming", "voicemail"], full: true,
        query: "voicemail")
      let page = try await reader.page(request)
      let key = try #require(page.records.first?.rawRecordKey)
      let checks = MCPAuthorizationChecks()
      let record = try await MCPReadBudget.$checks.withValue(checks) {
        try await reader.read(rawRecordKey: key, request: request)
      }
      guard case .callHistory(_, _, _, _, _, let text)? = record?.payload else {
        Issue.record("Expected a linked synthetic voicemail")
        return
      }
      #expect(text?.contains("Synthetic Apple text") == true)
      try await checks.verify()
      let before = try ReaderPrivacy.snapshot([url])
      try ReaderFixture.database(fixture.source.database, "DELETE FROM ZSTOREDMESSAGE")
      #expect(try ReaderPrivacy.snapshot([url]) == before)
      await #expect(throws: MCPErrorPayload.serviceUnavailable()) { try await checks.verify() }
      #expect(try await reader.read(rawRecordKey: key, request: request) == nil)
    }
  }
#endif

extension CallHistoryReaderTests {
  @Test func discoveryRequiresARealServiceAndDirection() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    try seed()
    let reader = CallHistoryReader(url: url)
    for scope in [
      MCPResourceSelection(resourceIDs: [], fields: ["incoming"]),
      MCPResourceSelection(resourceIDs: ["phone"], fields: ["voicemail"]),
      MCPResourceSelection(resourceIDs: ["other"], fields: ["outgoing"]),
      MCPResourceSelection(resourceIDs: ["phone"], fields: ["incoming", "unknown"]),
    ] {
      #expect(await reader.status(for: scope) == .restricted)
    }
  }

  @Test func checkExclusionsBeforeContactAndVoicemailLookup() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    try seed()
    let reader = CallHistoryReader(url: url)
    let request = ReaderFixture.request(
      .callHistory, ids: ["phone", "facetime"], fields: ["incoming", "outgoing", "voicemail"],
      full: true, contacts: true)
    let keys = try await reader.page(request).records.map(\.rawRecordKey)
    try #require(keys.count == 4)
    try ReaderFixture.database(
      url,
      """
      ALTER TABLE ZCALLRECORD ADD COLUMN ZUSEDEMERGENCYVIDEOSTREAMING INTEGER;
      ALTER TABLE ZCALLRECORD ADD COLUMN ZJUNKIDENTIFICATIONCATEGORY TEXT;
      ALTER TABLE ZCALLRECORD ADD COLUMN ZJUNKCONFIDENCE INTEGER;
      UPDATE ZCALLRECORD SET ZUSEDEMERGENCYVIDEOSTREAMING=1 WHERE Z_PK=1;
      UPDATE ZCALLRECORD SET ZJUNKIDENTIFICATIONCATEGORY='spam' WHERE Z_PK=2;
      UPDATE ZCALLRECORD SET ZJUNKCONFIDENCE=1 WHERE Z_PK=3;
      CREATE TABLE ZEMERGENCYMEDIAITEM (Z_PK INTEGER PRIMARY KEY, ZUPLOADEDFORCALL INTEGER);
      CREATE INDEX byCall ON ZEMERGENCYMEDIAITEM(ZUPLOADEDFORCALL);
      CREATE TABLE Z_2REMOTEPARTICIPANTHANDLES (
        Z_2REMOTEPARTICIPANTCALLS INTEGER, Z_4REMOTEPARTICIPANTHANDLES INTEGER,
        PRIMARY KEY(Z_2REMOTEPARTICIPANTCALLS,Z_4REMOTEPARTICIPANTHANDLES));
      INSERT INTO Z_2REMOTEPARTICIPANTHANDLES VALUES (4,42),(4,43);
      """)
    let protected = CallHistoryReader(
      url: url,
      contacts: .init(
        authorized: { true },
        matches: { _ in
          Issue.record("Unexpected name lookup")
          return []
        }),
      voicemail: .init(
        identities: { _ in
          Issue.record("Unexpected voicemail lookup")
          return [:]
        }, text: { _, _ in nil }))
    #expect(try await protected.page(request).records.isEmpty)
    for key in keys {
      #expect(try await protected.read(rawRecordKey: key, request: request) == nil)
    }
    try ReaderFixture.database(
      url,
      """
      DELETE FROM Z_2REMOTEPARTICIPANTHANDLES WHERE Z_4REMOTEPARTICIPANTHANDLES=43;
      INSERT INTO ZEMERGENCYMEDIAITEM VALUES (1,4);
      """)
    #expect(try await protected.page(request).records.isEmpty)
    try ReaderFixture.database(url, "DROP INDEX byCall")
    #expect(await reader.status() == .restricted)
  }
}
