import Foundation
import Testing

@testable import RelayReadModel

@Suite("WhatsApp Desktop • read-only adapter")
struct WhatsAppReaderTests {
  // Both layout approvals below are local to the synthetic store. The extra flag
  // bits model independently prohibited states, not reverse-engineered live values.
  func fixture(quoted: Bool = true) throws -> (URL, WhatsAppReader) {
    let file = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(
      UUID().uuidString)
    let info = file.appendingPathExtension("plist")
    let app = ["CFBundleIdentifier": "net.whatsapp.WhatsApp", "CFBundleVersion": "fixture"]
    try PropertyListSerialization.data(fromPropertyList: app, format: .binary, options: 0).write(
      to: info)
    let models = ["NSStoreModelVersionHashes": ["Message": Data([0, 1, 2, 3])]]
    let plist = try PropertyListSerialization.data(
      fromPropertyList: models, format: .binary, options: 0)
    let hex = plist.map { String(format: "%02x", $0) }.joined()
    let quoteColumn = quoted ? ", ZQUOTEDMESSAGE INTEGER, ZGROUPMEMBER INTEGER" : ""
    try ReaderFixture.database(
      file,
      """
      CREATE TABLE Z_METADATA (Z_VERSION INTEGER PRIMARY KEY, Z_UUID TEXT, Z_PLIST BLOB);
      INSERT INTO Z_METADATA VALUES (1, '7AC37EB0-F875-4E38-9C72-D7198B6C9195', X'\(hex)');
      CREATE TABLE ZWACHATSESSION (
        Z_PK INTEGER PRIMARY KEY, ZSESSIONTYPE INTEGER, ZCONTACTJID TEXT, ZPARTNERNAME TEXT,
        ZREMOVED INTEGER DEFAULT 0, ZHIDDEN INTEGER DEFAULT 0, ZFLAGS INTEGER DEFAULT 272
      );
      CREATE TABLE ZWAMESSAGE (
        Z_PK INTEGER PRIMARY KEY, ZCHATSESSION INTEGER, ZMESSAGEDATE REAL DEFAULT 700000000,
        ZSTANZAID TEXT, ZISFROMME INTEGER DEFAULT 0, ZTEXT TEXT, ZMESSAGETYPE INTEGER DEFAULT 0,
        ZMEDIAITEM INTEGER, ZMESSAGESTATUS INTEGER DEFAULT 2, ZFLAGS INTEGER DEFAULT 16777216,
        ZPARENTMESSAGE INTEGER \(quoteColumn)
      );
      CREATE INDEX byChatDate ON ZWAMESSAGE (ZCHATSESSION, ZMESSAGEDATE);
      INSERT INTO ZWACHATSESSION (Z_PK, ZSESSIONTYPE, ZCONTACTJID, ZPARTNERNAME, ZFLAGS) VALUES
        (1, 0, 'a@s.whatsapp.net', 'After school', 272),
        (2, 0, 'b@lid', 'After school', 272),
        (3, 1, 'c@g.us', 'The group', 256),
        (4, 0, 'd@lid', 'Locked', 273),
        (5, 0, 'e@lid', 'Hidden', 272),
        (6, 0, 'f@lid', 'Removed', 272),
        (7, 0, 'g@lid', 'Protected messages only', 272),
        (8, 0, 'h@lid', 'a@s.whatsapp.net', 272);
      UPDATE ZWACHATSESSION SET ZHIDDEN = 1 WHERE Z_PK = 5;
      UPDATE ZWACHATSESSION SET ZREMOVED = 1 WHERE Z_PK = 6;
      INSERT INTO ZWAMESSAGE (Z_PK, ZCHATSESSION, ZSTANZAID, ZTEXT) VALUES
        (1, 1, 'first', 'Blue apples'),
        (2, 2, 'second', 'Green bananas'),
        (3, 3, 'third', 'Group message'),
        (4, 4, 'fourth', 'Restricted'),
        (5, 5, 'fifth', 'Restricted'),
        (6, 6, 'sixth', 'Restricted'),
        (7, 7, 'seventh', 'Restricted'),
        (8, 8, 'eighth', 'Restricted');
      UPDATE ZWAMESSAGE SET ZFLAGS = 16777217 WHERE Z_PK = 7;
      """)
    if quoted {
      try ReaderFixture.database(
        file,
        """
        CREATE TABLE ZWAGROUPMEMBER (
          Z_PK INTEGER PRIMARY KEY, ZCHATSESSION INTEGER, ZISACTIVE INTEGER, ZCONTACTNAME TEXT
        );
        INSERT INTO ZWAGROUPMEMBER VALUES (1,3,1,'Casey');
        UPDATE ZWAMESSAGE SET ZGROUPMEMBER=1 WHERE Z_PK=3;
        """)
    }
    let fingerprint = try WhatsAppReader.fingerprint(ReadOnlyStore(file), appInfo: info)
    return (file, WhatsAppReader(url: file, appInfo: info, verifiedLayouts: [fingerprint]))
  }

  @Test(arguments: [false, true])
  func permissionsAndStableIdentifiers(quoted: Bool) async throws {
    let (file, reader) = try fixture(quoted: quoted)
    defer {
      try? FileManager.default.removeItem(at: file)
      try? FileManager.default.removeItem(at: file.appendingPathExtension("plist"))
    }
    let original = try Data(contentsOf: file)
    let resources = try await reader.resources()
    try #require(resources.map(\.title) == ["After school", "After school", "The group"])
    #expect(resources[0].id != resources[1].id)
    #expect(resources.allSatisfy { !$0.id.contains("@") })
    let first: Set<String> = [resources[0].id]
    let second: Set<String> = [resources[1].id]
    let search = ReaderFixture.request(.whatsapp, ids: first, query: "school")
    let page = try await reader.page(search)
    let summary = try #require(page.records.first)
    #expect(summary.timestamp == Date(timeIntervalSinceReferenceDate: 700_000_000))
    #expect(!summary.matchesLiteralQuery("apples"))
    #expect(!summary.hasPreview)
    let key = summary.rawRecordKey
    let denied = try await reader.read(rawRecordKey: key, request: search)
    #expect(denied == nil)
    for request in [
      ReaderFixture.request(.whatsapp, ids: first, query: "apples"),
      ReaderFixture.request(.whatsapp, ids: second, full: true, query: "apples"),
      ReaderFixture.request(.whatsapp, ids: first, full: true, query: "bananas"),
    ] {
      let hidden = try await reader.page(request)
      #expect(hidden.records.isEmpty && hidden.nextCursor == nil)
    }
    let other = ReaderFixture.request(.whatsapp, ids: second, full: true)
    let outOfScope = try await reader.read(rawRecordKey: key, request: other)
    #expect(outOfScope == nil)
    let full = ReaderFixture.request(.whatsapp, ids: first, full: true, query: "APPLES")
    let results = try await reader.page(full)
    #expect(results.records.map(\.rawRecordKey) == [key])
    let read = try await reader.read(rawRecordKey: key, request: full)
    #expect(
      read?.payload
        == .whatsapp(
          chatKind: "direct", sender: "After school", direction: "incoming", text: "Blue apples"))
    #expect(try Data(contentsOf: file) == original)
    try ReaderFixture.database(file, "UPDATE ZWACHATSESSION SET ZFLAGS=273 WHERE Z_PK=1;")
    let locked = try await reader.read(rawRecordKey: key, request: full)
    #expect(locked == nil)
    try ReaderFixture.database(
      file, "UPDATE ZWACHATSESSION SET ZFLAGS=272, ZCONTACTJID='new@lid' WHERE Z_PK=1;")
    let replaced = try await reader.page(full)
    #expect(replaced.records.isEmpty)
  }

  @Test func rejectsProtectedRowsAndSensitiveSearch() async throws {
    let (file, reader) = try fixture()
    defer {
      try? FileManager.default.removeItem(at: file)
      try? FileManager.default.removeItem(at: file.appendingPathExtension("plist"))
    }
    try ReaderFixture.database(
      file,
      """
      INSERT INTO ZWAMESSAGE (ZCHATSESSION, ZSTANZAID, ZTEXT, ZFLAGS) VALUES
        (3, 'deleted', 'Restricted', 16777217),
        (3, 'disappearing', 'Restricted', 16777218),
        (3, 'view-once', 'Restricted', 16777220),
        (3, 'revoked', 'Restricted', 16777224),
        (3, 'edited', 'Restricted', 16777232),
        (3, 'unknown', 'Restricted', NULL);
      INSERT INTO ZWAMESSAGE (ZCHATSESSION, ZSTANZAID, ZTEXT, ZMEDIAITEM) VALUES (3, 'media', 'Restricted', 1);
      INSERT INTO ZWAMESSAGE (ZCHATSESSION, ZSTANZAID, ZTEXT, ZQUOTEDMESSAGE) VALUES (3, 'quote', 'Restricted', 1);
      INSERT INTO ZWAMESSAGE (ZCHATSESSION, ZSTANZAID, ZTEXT, ZMESSAGETYPE) VALUES (3, 'link', 'Restricted', 7);
      INSERT INTO ZWAMESSAGE (ZCHATSESSION, ZSTANZAID, ZTEXT) VALUES
        (3, 'otp', 'Your verification code is 492817.'),
        (3, 'handle', 'example@s.whatsapp.net'),
        (3, 'oversized', 'oversized' || printf('%065536d', 0));
      INSERT INTO ZWAMESSAGE (ZCHATSESSION, ZSTANZAID, ZTEXT, ZISFROMME, ZFLAGS)
      VALUES (3, 'outgoing', 'From me', 1, 16777280);
      """)
    let resources = try await reader.resources()
    let group = try #require(resources.first { $0.title == "The group" })
    for query in ["Restricted", "492817", "whatsapp.net", "oversized"] {
      let request = ReaderFixture.request(.whatsapp, ids: [group.id], full: true, query: query)
      let result = try await reader.page(request)
      #expect(result.records.isEmpty)
    }
    let named = ReaderFixture.request(.whatsapp, ids: [group.id], query: "Casey", contacts: true)
    let anonymous = ReaderFixture.request(.whatsapp, ids: [group.id], query: "Casey")
    let resolved = try await reader.page(named)
    #expect(resolved.records.map(\.snippet) == ["Casey"])
    let withheld = try await reader.page(anonymous)
    #expect(withheld.records.isEmpty)
    try ReaderFixture.database(file, "UPDATE ZWAGROUPMEMBER SET ZCHATSESSION=2;")
    let wrongChat = try await reader.page(named)
    #expect(wrongChat.records.isEmpty)
    let full = ReaderFixture.request(.whatsapp, ids: [group.id], full: true)
    let result = try await reader.page(full)
    #expect(result.records.count == 5)
    let record = try #require(result.records.first)
    let detail = try await reader.read(rawRecordKey: record.rawRecordKey, request: full)
    #expect(
      detail?.payload
        == .whatsapp(chatKind: "group", sender: "Me", direction: "outgoing", text: "From me"))
    try ReaderFixture.database(
      file, "UPDATE ZWAMESSAGE SET ZSTANZAID = 'replacement' WHERE ZSTANZAID = 'outgoing';")
    let stale = try await reader.read(rawRecordKey: record.rawRecordKey, request: full)
    #expect(stale == nil)
  }

  @Test func seekPastFirstWindowAndRejectStaleCursor() async throws {
    let (file, reader) = try fixture()
    defer {
      try? FileManager.default.removeItem(at: file)
      try? FileManager.default.removeItem(at: file.appendingPathExtension("plist"))
    }
    try ReaderFixture.database(
      file,
      """
      WITH RECURSIVE numbers(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM numbers WHERE n<250)
      INSERT INTO ZWAMESSAGE (ZCHATSESSION, ZSTANZAID, ZTEXT) SELECT 1, 'added' || n, 'Other text' FROM numbers;
      """)
    let chats = try await reader.resources()
    let id = try #require(chats.first?.id)
    let request = ReaderFixture.request(.whatsapp, ids: [id], full: true, query: "apples")
    let page = try await reader.page(request)
    #expect(page.records.isEmpty)
    let cursor = try #require(page.nextCursor)
    let next = ReaderFixture.request(
      .whatsapp, ids: [id], full: true, query: "apples", cursor: cursor, snapshot: page.snapshot)
    let result = try await reader.page(next)
    #expect(result.records.count == 1 && result.nextCursor == nil)
    try ReaderFixture.database(file, "UPDATE ZWACHATSESSION SET ZREMOVED=1 WHERE Z_PK=1;")
    await #expect(throws: MCPErrorPayload.cursorInvalid()) { try await reader.page(next) }
  }

  @Test func bodyAndDetailLimitsAreIndependent() async throws {
    let (file, reader) = try fixture()
    defer {
      try? FileManager.default.removeItem(at: file)
      try? FileManager.default.removeItem(at: file.appendingPathExtension("plist"))
    }
    let resources = try await reader.resources()
    let id = try #require(resources.first?.id)
    let full = ReaderFixture.request(.whatsapp, ids: [id], full: true)
    let page = try await reader.page(full)
    let key = try #require(page.records.first?.rawRecordKey)
    let body = String(repeating: "🫐", count: 16_384)
    try ReaderFixture.database(file, "UPDATE ZWAMESSAGE SET ZTEXT = '\(body)' WHERE Z_PK = 1;")
    let exact = try await reader.read(rawRecordKey: key, request: full)
    let record = try #require(exact)
    if case .whatsapp(let detail) = record.toItemDetail(id: "opaque", previewPermitted: false) {
      #expect(detail.truncated)
      let clipped = try #require(detail.text)
      #expect(!clipped.isEmpty && clipped.utf8.count <= 24 * 1024)
      #expect(body.hasPrefix(clipped))
    } else {
      Issue.record("Unexpected item type")
    }
    try ReaderFixture.database(file, "UPDATE ZWAMESSAGE SET ZTEXT = ZTEXT || '!' WHERE Z_PK = 1;")
    let oversized = try await reader.read(rawRecordKey: key, request: full)
    #expect(
      oversized?.payload
        == .whatsapp(chatKind: "direct", sender: "After school", direction: "incoming", text: nil))
  }

  @Test func emptyLayoutListRejectsBeforeProbingMissingFiles() async {
    let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let reader = WhatsAppReader(
      url: missing.appendingPathComponent("ChatStorage.sqlite"),
      appInfo: missing.appendingPathComponent("Info.plist"), verifiedLayouts: [])
    let request = ReaderFixture.request(.whatsapp, ids: ["1-fixture"], full: true)
    // A file probe would report a missing store, not an unsupported build.
    await #expect(throws: ReaderError.unsupported) { try await reader.probeAccess(for: nil) }
    #expect(await reader.status(for: request.selection) == .restricted)
    await #expect(throws: ReaderError.unsupported) { try await reader.resources() }
    await #expect(throws: ReaderError.unsupported) { try await reader.page(request) }
    await #expect(throws: ReaderError.unsupported) {
      try await reader.read(rawRecordKey: "1-fixture", request: request)
    }
    #expect(!FileManager.default.fileExists(atPath: missing.path))
  }

  @Test func rejectsUnsupportedLayout() async throws {
    let (file, reader) = try fixture()
    defer {
      try? FileManager.default.removeItem(at: file)
      try? FileManager.default.removeItem(at: file.appendingPathExtension("plist"))
    }
    let unapproved = WhatsAppReader(url: file, appInfo: file.appendingPathExtension("plist"))
    await #expect(throws: ReaderError.unsupported) { try await unapproved.resources() }
    let info = file.appendingPathExtension("plist")
    let original = try Data(contentsOf: info)
    let update = ["CFBundleIdentifier": "net.whatsapp.WhatsApp", "CFBundleVersion": "updated"]
    try PropertyListSerialization.data(fromPropertyList: update, format: .binary, options: 0).write(
      to: info)
    await #expect(throws: ReaderError.unsupported) { try await reader.resources() }
    try original.write(to: info)
    try ReaderFixture.database(file, "DROP INDEX byChatDate;")
    await #expect(throws: ReaderError.unsupported) { try await reader.resources() }
    try ReaderFixture.database(
      file,
      """
      CREATE INDEX byChatDate ON ZWAMESSAGE (ZCHATSESSION, ZMESSAGEDATE);
      ALTER TABLE ZWAMESSAGE ADD COLUMN ZREDACTED INTEGER;
      """)
    await #expect(throws: ReaderError.unsupported) { try await reader.resources() }
  }
}

extension WhatsAppReaderTests {
  private func replaceChats(_ file: URL, count: Int) throws {
    try ReaderFixture.database(
      file,
      """
      DELETE FROM ZWAMESSAGE;
      DELETE FROM ZWACHATSESSION;
      WITH RECURSIVE chats(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM chats WHERE n<\(count))
      INSERT INTO ZWACHATSESSION (Z_PK,ZSESSIONTYPE,ZCONTACTJID,ZPARTNERNAME)
        SELECT n,0,'chat-'||n||'@lid','Chat '||n FROM chats;
      INSERT INTO ZWAMESSAGE (Z_PK,ZCHATSESSION,ZSTANZAID,ZTEXT)
        SELECT Z_PK,Z_PK,'message-'||Z_PK,'Message '||Z_PK FROM ZWACHATSESSION;
      """)
  }

  @Test func discoverySeeksBeyondUnsafeLabelWithoutExpandingAccess() async throws {
    let (file, reader) = try fixture()
    defer {
      try? FileManager.default.removeItem(at: file)
      try? FileManager.default.removeItem(at: file.appendingPathExtension("plist"))
    }
    try replaceChats(file, count: 254)
    try ReaderFixture.database(
      file,
      """
      UPDATE ZWACHATSESSION SET ZPARTNERNAME='unsafe@lid' WHERE Z_PK=250;
      UPDATE ZWACHATSESSION SET ZFLAGS=273 WHERE Z_PK=251;
      UPDATE ZWAMESSAGE SET ZFLAGS=16777217 WHERE Z_PK=252;
      UPDATE ZWAMESSAGE SET ZTEXT='Late marker' WHERE Z_PK=254;
      """)
    let choices = try await reader.resources()
    let ids = Set(choices.map(\.id))
    try #require(choices.count == 251 && ids.count == 251)
    #expect(choices.prefix(249).map(\.title) == (1...249).map { "Chat \($0)" })
    #expect(choices.suffix(2).map(\.title) == ["Chat 253", "Chat 254"])
    let last = choices[250]
    let late = ReaderFixture.request(.whatsapp, ids: [last.id], full: true, query: "Late marker")
    let page = try await reader.page(late)
    let record = try #require(page.records.first)
    #expect(record.title == "Chat 254")
    let detail = try await reader.read(rawRecordKey: record.rawRecordKey, request: late)
    #expect(detail?.resourceID == last.id)
    let early = ReaderFixture.request(
      .whatsapp, ids: ids.subtracting([last.id]), full: true, query: "Late marker")
    #expect(try await reader.page(early).records.isEmpty)
    #expect(try await reader.read(rawRecordKey: record.rawRecordKey, request: early) == nil)
    let first = ReaderFixture.request(.whatsapp, ids: [choices[0].id], full: true)
    let firstPage = try await reader.page(first)
    let firstKey = try #require(firstPage.records.first?.rawRecordKey)
    #expect(try await reader.read(rawRecordKey: firstKey, request: late) == nil)
    let oversized = ReaderFixture.request(.whatsapp, ids: ids, full: true)
    #expect(await reader.status(for: oversized.selection) == .restricted)
    await #expect(throws: ReaderError.tooLarge) { try await reader.page(oversized) }
    await #expect(throws: ReaderError.tooLarge) {
      try await reader.read(rawRecordKey: firstKey, request: oversized)
    }
  }

  @Test func overflowingPickerRetainsBoundedAccessToSavedChoices() async throws {
    let (file, reader) = try fixture(quoted: false)
    defer {
      try? FileManager.default.removeItem(at: file)
      try? FileManager.default.removeItem(at: file.appendingPathExtension("plist"))
    }
    try replaceChats(file, count: 4000)
    let choices = try await reader.resources()
    try #require(choices.count == 4000)
    let saved = ReaderFixture.request(.whatsapp, ids: [choices[3999].id])
    try ReaderFixture.database(
      file,
      """
      INSERT INTO ZWACHATSESSION (Z_PK,ZSESSIONTYPE,ZCONTACTJID,ZPARTNERNAME)
        VALUES (9000,0,'extra@lid','Unapproved');
      INSERT INTO ZWAMESSAGE (Z_PK,ZCHATSESSION,ZSTANZAID,ZTEXT)
        VALUES (9000,9000,'extra','Unapproved');
      """)
    await #expect(throws: ReaderError.tooLarge) { try await reader.resources() }
    let page = try await reader.page(saved)
    #expect(page.records.map(\.title) == ["Chat 4000"])
    #expect(page.nextCursor == nil)
  }
}

extension WhatsAppReaderTests {
  @Test(arguments: [
    "ZTEXT=NULL", "ZTEXT=''", "ZTEXT=char(9,10,11,12,13,32)", "ZTEXT=X'416263'",
    "ZTEXT='Blue' || char(0) || 'apples'", "ZSTANZAID=char(9,32)",
    "ZSTANZAID='first' || char(0) || 'more'",
    "ZFLAGS=16777224", "ZFLAGS=16777232",
  ])
  func withholdsInvalidatedMessage(_ change: String) async throws {
    let (file, reader) = try fixture()
    defer {
      try? FileManager.default.removeItem(at: file)
      try? FileManager.default.removeItem(at: file.appendingPathExtension("plist"))
    }
    let choices = try await reader.resources()
    let id = try #require(choices.first?.id)
    let full = ReaderFixture.request(.whatsapp, ids: [id], full: true)
    let page = try await reader.page(full)
    let key = try #require(page.records.first?.rawRecordKey)
    try ReaderFixture.database(file, "UPDATE ZWAMESSAGE SET \(change) WHERE Z_PK=1;")

    let remaining = try await reader.resources()
    #expect(remaining.map(\.id) == choices.dropFirst().map(\.id))
    for request in [
      full, ReaderFixture.request(.whatsapp, ids: [id], query: "school"),
      ReaderFixture.request(.whatsapp, ids: [id], full: true, query: "apples"),
    ] {
      let hidden = try await reader.page(request)
      #expect(hidden.records.isEmpty && hidden.nextCursor == nil)
    }
    #expect(try await reader.read(rawRecordKey: key, request: full) == nil)
  }

  @Test func encodedHandlesAreExcludedBeforeDiscoveryAndMatching() async throws {
    let (file, reader) = try fixture()
    defer {
      try? FileManager.default.removeItem(at: file)
      try? FileManager.default.removeItem(at: file.appendingPathExtension("plist"))
    }
    try ReaderFixture.database(
      file,
      """
      UPDATE ZWACHATSESSION SET ZPARTNERNAME='User%40s.whatsapp.net' WHERE Z_PK=1;
      UPDATE ZWACHATSESSION SET ZPARTNERNAME='100% ready' WHERE Z_PK=2;
      UPDATE ZWAGROUPMEMBER SET ZCONTACTNAME='Robin%2540LiD' WHERE Z_PK=1;
      UPDATE ZWAMESSAGE SET ZTEXT='100% ready for Team%2540g%252Eus' WHERE Z_PK=3;
      """)
    let choices = try await reader.resources()
    #expect(choices.map(\.title) == ["100% ready", "The group"])
    let group = try #require(choices.last?.id)
    for query in ["Robin", "Team", "100% ready"] {
      let request = ReaderFixture.request(
        .whatsapp, ids: [group], full: true, query: query, contacts: true)
      let hidden = try await reader.page(request)
      #expect(hidden.records.isEmpty)
    }
    let full = ReaderFixture.request(.whatsapp, ids: [group], full: true, contacts: true)
    let page = try await reader.page(full)
    let record = try #require(page.records.first)
    #expect(record.snippet == "Group member")
    let detail = try await reader.read(rawRecordKey: record.rawRecordKey, request: full)
    #expect(
      detail?.payload
        == .whatsapp(
          chatKind: "group", sender: "Group member", direction: "incoming", text: nil))
  }
}

extension WhatsAppReaderTests {
  @Test(arguments: [
    """
    ALTER TABLE Z_METADATA RENAME TO other_metadata;
    CREATE VIEW Z_METADATA AS SELECT * FROM other_metadata;
    """,
    "ALTER TABLE Z_METADATA ADD COLUMN ZEXTRA INTEGER GENERATED ALWAYS AS (1) VIRTUAL;",
    "INSERT INTO Z_METADATA VALUES (2, 'unexpected', NULL);",
  ])
  func rejectsUntrustedMetadataBeforeFingerprinting(_ sql: String) throws {
    let (file, _) = try fixture()
    let info = file.appendingPathExtension("plist")
    defer {
      try? FileManager.default.removeItem(at: file)
      try? FileManager.default.removeItem(at: info)
    }
    try ReaderFixture.database(file, sql)
    #expect(throws: ReaderError.unsupported) {
      try WhatsAppReader.fingerprint(ReadOnlyStore(file), appInfo: info)
    }
  }

  @Test(arguments: [
    """
    ALTER TABLE ZWACHATSESSION RENAME TO prior;
    CREATE TABLE ZWACHATSESSION AS SELECT * FROM prior;
    """,
    """
    ALTER TABLE ZWAMESSAGE RENAME TO prior;
    CREATE TABLE ZWAMESSAGE AS SELECT * FROM prior;
    CREATE INDEX currentChatDate ON ZWAMESSAGE (ZCHATSESSION, ZMESSAGEDATE);
    """,
    """
    ALTER TABLE ZWAGROUPMEMBER RENAME TO prior;
    CREATE TABLE ZWAGROUPMEMBER (
      Z_PK INTEGER, ZCHATSESSION INTEGER, ZISACTIVE INTEGER, ZCONTACTNAME TEXT,
      PRIMARY KEY (Z_PK, ZCHATSESSION)
    );
    INSERT INTO ZWAGROUPMEMBER SELECT * FROM prior;
    """,
    """
    ALTER TABLE ZWAGROUPMEMBER RENAME TO prior;
    CREATE TABLE ZWAGROUPMEMBER (
      Z_PK TEXT PRIMARY KEY, ZCHATSESSION INTEGER, ZISACTIVE INTEGER, ZCONTACTNAME TEXT
    );
    INSERT INTO ZWAGROUPMEMBER SELECT * FROM prior;
    """,
  ])
  func rejectsAmbiguousKeysEvenWithMatchingFingerprint(_ sql: String) async throws {
    let (file, _) = try fixture()
    let info = file.appendingPathExtension("plist")
    defer {
      try? FileManager.default.removeItem(at: file)
      try? FileManager.default.removeItem(at: info)
    }
    try ReaderFixture.database(file, sql)
    let fingerprint = try WhatsAppReader.fingerprint(ReadOnlyStore(file), appInfo: info)
    let reader = WhatsAppReader(url: file, appInfo: info, verifiedLayouts: [fingerprint])
    await #expect(throws: ReaderError.unsupported) { try await reader.resources() }
  }
}
