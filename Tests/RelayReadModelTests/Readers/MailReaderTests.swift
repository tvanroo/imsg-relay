import Foundation
import SQLite3
import Testing

@testable import RelayReadModel

@Suite("Scoped Mail reader")
struct MailReaderTests {
  struct Fixture {
    let root: URL
    let index: URL
    let store: URL
    let file: URL
    let reader: MailReader
    let inbox: String
    let other: String

    init(second: String = "BBBBBBBB-0000-4000-8000-000000000002") async throws {
      let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
      root = directory
      index = directory.appendingPathComponent("MailData/Envelope Index")
      let account = "AAAAAAAA-0000-4000-8000-000000000001"
      store = directory.appendingPathComponent("\(account)/INBOX.mbox")
      file = store.appendingPathComponent("\(second)/Data/2/1/Messages/12345.emlx")
      for url in [index, file] {
        try FileManager.default.createDirectory(
          at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      }
      try ReaderFixture.database(
        index,
        """
        CREATE TABLE mailboxes (ROWID INTEGER PRIMARY KEY, url TEXT);
        INSERT INTO mailboxes VALUES (1, 'imap://\(account)/INBOX'),(2, 'imap://\(second)/INBOX'),
          (3,'imap://\(account)/%2E%2E/Secret'), (4,'imap://\(account)/Trash'), (5,'imap://\(account)/One%2FTwo');
        CREATE TABLE subjects (ROWID INTEGER PRIMARY KEY, subject TEXT);
        INSERT INTO subjects VALUES (1,'Rain check'), (2,'Hidden field'), (3, 'Your verification code is 333333');
        CREATE TABLE addresses (ROWID INTEGER PRIMARY KEY, address TEXT);
        INSERT INTO addresses VALUES (1,'pat@example.invalid');
        CREATE TABLE message_global_data (ROWID INTEGER PRIMARY KEY, message_id_header TEXT);
        INSERT INTO message_global_data VALUES (1,'<one@example.invalid>'), (2,'<two@example.invalid>');
        CREATE TABLE messages (ROWID INTEGER PRIMARY KEY, mailbox INTEGER, date_received INTEGER,
          subject INTEGER, sender INTEGER, global_message_id INTEGER, flags INTEGER, deleted INTEGER,
          encrypted INTEGER, original_mailbox INTEGER);
        CREATE INDEX byBox ON messages(mailbox, deleted, date_received DESC, ROWID DESC);
        INSERT INTO messages VALUES
          (12345,1,1700000000,1,1,1,0,0,0,0),(12344,1,1700000000,1,1,2,1,0,0,0),
          (12346,2,1700000000,1,1,1,0,0,0,0),(12347,2,1700000001,2,1,1,0,0,0,0),
          (12348,1,1700000000,2,1,1,0,1,0,0),(12349,1,1700000000,2,1,1,0,0,1,0),
          (12350,1,1700000000,2,1,1,8,0,0,0),(12351,1,1700000000,2,1,1,0,0,0,2),
          (12352,1,1700000000,3,1,1,0,0,0,0);
        """)
      reader = MailReader(root: directory)
      let choices = try await reader.resources()
      guard choices.count == 2 else { throw ReaderError.invalid }
      inbox = choices[0].id
      other = choices[1].id
    }

    var full: MCPScopedReadRequest { ReaderFixture.request(.mail, ids: [inbox], full: true) }

    func write(_ part: String, id: String = "one", to target: URL? = nil) throws {
      let source =
        "From: Pat <pat@example.invalid>\r\nMessage-ID: <\(id)@example.invalid>\r\n" + part
      try Data("\(source.utf8.count)\n\(source)<plist>unrelated</plist>".utf8).write(
        to: target ?? file)
    }

    func lookup(_ key: String) async throws -> String? {
      let record = try await reader.read(rawRecordKey: key, request: full)
      guard case .mail(_, _, let body, let available) = record?.payload else {
        throw ReaderError.invalid
      }
      guard available == (body != nil) else { throw ReaderError.invalid }
      return body
    }
  }

  @Test func temporaryLockWithholdsDataAndRecoversWithoutPermissionChange() async throws {
    let f = try await Fixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let readers: [MCPSource: any MCPScopedSourceReading] = [.mail: f.reader]
    let checker = LiveTCCAuthorizationChecker(scopedReaders: readers)
    let policy = MCPPolicyStore(fileURL: f.root.appendingPathComponent("policy.json"))
    let token = UUID().uuidString
    let caller = MCPCallerKind.localAssistant(id: token, catalogRevision: .expanded)
    try policy.update {
      $0.local = [.mail]
      $0.localContentSources = [.mail]
    }
    try policy.setSelections([.mail: f.full.selection], for: .local(token: token))
    let service = LiveReadModelService(
      policyStore: policy, tccChecker: checker, fixtureBackend: InMemoryFixtureReadBackend(),
      scopedReaders: readers)
    let checks = MCPAuthorizationChecks()
    let first = try await MCPReadBudget.$checks.withValue(checks) {
      try await service.listItems(source: .mail, limit: 1, cursor: nil, caller: caller)
    }
    let id = try #require(first.items.first?.id)
    var writer: OpaquePointer?
    try #require(sqlite3_open(f.index.path, &writer) == SQLITE_OK)
    defer { sqlite3_close(writer) }
    try #require(sqlite3_exec(writer, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK)
    #expect(try await service.listSources(caller: caller).isEmpty)
    await #expect(throws: MCPErrorPayload.serviceUnavailable()) {
      try await service.listItems(source: .mail, limit: 1, cursor: nil, caller: caller)
    }
    await #expect(throws: MCPErrorPayload.serviceUnavailable()) {
      try await service.readItem(source: .mail, id: id, caller: caller)
    }
    await #expect(throws: MCPErrorPayload.serviceUnavailable()) { try await checks.verify() }
    try #require(sqlite3_exec(writer, "ROLLBACK", nil, nil, nil) == SQLITE_OK)
    try await checks.verify()
    #expect(try await service.listSources(caller: caller).count == 1)
    _ = try await service.readItem(source: .mail, id: id, caller: caller)
    await #expect(throws: MCPErrorPayload.tccRequired()) {
      try await checker.requireAccess(for: .mail, selection: .init(resourceIDs: ["not-approved"]))
    }
  }

  @Test func scopedSearchAndDetail() async throws {
    let f = try await Fixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let before = try Data(contentsOf: f.index)
    try f.write("Content-Type: text/plain\r\n\r\nApproved details")
    let page = try await f.reader.page(f.full)
    #expect(page.records.count == 2)
    #expect(page.records.first?.timestamp?.timeIntervalSince1970 == 1_700_000_000)
    let key = try #require(page.records.first?.rawRecordKey)
    #expect(try await f.lookup(key) == "Approved details")
    let combined = ReaderFixture.request(.mail, ids: [f.inbox, f.other])
    let ordered = try await f.reader.page(combined)
    #expect(ordered.records.map(\.resourceID) == [f.other, f.other, f.inbox, f.inbox])
    let other = ReaderFixture.request(.mail, ids: [f.other], full: true)
    #expect(try await f.reader.read(rawRecordKey: key, request: other) == nil)
    let search = ReaderFixture.request(.mail, ids: [f.inbox], query: "Rain check")
    #expect(try await f.reader.read(rawRecordKey: key, request: search) == nil)
    #expect(try await f.reader.page(search).records.count == 2)
    for word in ["Approved", "Hidden", "333333"] {
      let query = ReaderFixture.request(.mail, ids: [f.inbox], query: word)
      #expect(try await f.reader.page(query).records.isEmpty)
    }
    #expect(try Data(contentsOf: f.index) == before)
  }

  @Test func seekAndInvalidate() async throws {
    let f = try await Fixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let first = try await f.reader.page(ReaderFixture.request(.mail, ids: [f.inbox], limit: 1))
    let key = try #require(first.records.first?.rawRecordKey)
    let cursor = try #require(first.nextCursor)
    let continuation = ReaderFixture.request(
      .mail, ids: [f.inbox], cursor: cursor, snapshot: first.snapshot)
    let second = try await f.reader.page(continuation)
    #expect(second.records.count == 1)
    #expect(second.records.first?.rawRecordKey != key)
    #expect(second.nextCursor == nil)
    try ReaderFixture.database(f.index, "UPDATE messages SET mailbox=2 WHERE ROWID=12345")
    #expect(try await f.reader.read(rawRecordKey: key, request: f.full) == nil)
    await #expect(throws: MCPErrorPayload.cursorInvalid()) {
      try await f.reader.page(continuation)
    }
    try ReaderFixture.database(f.index, "DROP INDEX byBox")
    #expect(await f.reader.status() == .restricted)
  }

  @Test func partialMissingProtectedOrAmbiguous() async throws {
    let f = try await Fixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let page = try await f.reader.page(f.full)
    let key = try #require(page.records.first?.rawRecordKey)
    #expect(try await f.lookup(key) == nil)
    let partial = f.file.deletingLastPathComponent().appendingPathComponent("12345.partial.emlx")
    try f.write("Content-Type: text/plain\n\npartial")
    try FileManager.default.moveItem(at: f.file, to: partial)
    #expect(try await f.lookup(key) == nil)
    try f.write("Content-Type: application/pkcs7-mime\n\nprotected")
    #expect(try await f.reader.read(rawRecordKey: key, request: f.full) == nil)
    try f.write("Content-Type: text/plain\n\nprivate", id: "two")
    #expect(try await f.lookup(key) == nil)
    try f.write("Content-Type: text/plain\n\ncode is 343434")
    #expect(try await f.lookup(key) == nil)
    try Data("100\ntruncated".utf8).write(to: f.file)
    #expect(try await f.lookup(key) == nil)
    try f.write("Content-Type: text/plain\n\nconflict")
    let copy = f.store.appendingPathComponent("\(UUID().uuidString)/Data/2/1/Messages/12345.emlx")
    try FileManager.default.createDirectory(
      at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: f.file, to: copy)
    #expect(try await f.lookup(key) == nil)
  }

  @Test func mimeAlternatives() async throws {
    let f = try await Fixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let page = try await f.reader.page(f.full)
    let key = try #require(page.records.first?.rawRecordKey)
    try f.write(
      """
      Content-Type: multipart/mixed; boundary="outer"

      --outer
      Content-Type: text/plain
      Content-Disposition: attachment; filename="other.txt"

      unapproved
      --outer
      Content-Type: multipart/alternative;
        boundary=inner

      --inner
      Content-Type: text/html

      <p>alternate</p>
      --inner
      Content-Type: text/plain
      Content-Transfer-Encoding: quoted-printable

      chosen=20words
      --inner--
      --outer--
      """)
    #expect(try await f.lookup(key) == "chosen words")
    let html =
      "<script>hidden</script><img src='https://example.invalid'><p>useful</p><style>.hidden</style>"
    try f.write(
      "Content-Type: text/html\nContent-Transfer-Encoding: base64\n\n"
        + Data(html.utf8).base64EncodedString())
    #expect(try await f.lookup(key) == "useful")
    try f.write(
      "Content-Type: multipart/mixed; boundary=split\n\n"
        + String(repeating: "--split\nContent-Type: text/plain\n\ntext\n", count: 33) + "--split--")
    #expect(try await f.lookup(key) == nil)
  }

  @Test func restrictedMailboxesAndUnknownFlagsFailClosed() async throws {
    let f = try await Fixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let first = try await f.reader.page(f.full)
    let key = try #require(first.records.first?.rawRecordKey)
    try ReaderFixture.database(
      f.index,
      """
      ALTER TABLE mailboxes ADD COLUMN is_locked INTEGER DEFAULT 0;
      UPDATE mailboxes SET is_locked = 1 WHERE ROWID = 1;
      """)
    #expect(await f.reader.status(for: f.full.selection) == .restricted)
    let boxes = try await f.reader.resources()
    #expect(boxes.map(\.id) == [f.other])
    #expect(try await f.reader.read(rawRecordKey: key, request: f.full) == nil)
    await #expect(throws: MCPErrorPayload.sourceDenied()) {
      try await f.reader.page(f.full)
    }
    try ReaderFixture.database(f.index, "ALTER TABLE messages ADD COLUMN encryption_state INTEGER")
    await #expect(throws: ReaderError.unsupported) {
      try await f.reader.resources()
    }
    #expect(await f.reader.status() == .restricted)
  }

  @Test func boundedWindowContinuation() async throws {
    let f = try await Fixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    try ReaderFixture.database(
      f.index,
      """
      WITH RECURSIVE records(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM records WHERE n<250)
      INSERT INTO messages SELECT n,1,1800000000,2,1,1,1,0,0,0 FROM records;
      """)
    let selected: Set<String> = [f.inbox, f.other]
    let first = try await f.reader.page(
      ReaderFixture.request(.mail, ids: selected, query: "Rain check"))
    #expect(first.records.isEmpty)
    let cursor = try #require(first.nextCursor)
    let next = try await f.reader.page(
      ReaderFixture.request(
        .mail, ids: selected, query: "Rain check",
        cursor: cursor, snapshot: first.snapshot))
    #expect(next.records.count == 3)
    #expect(next.nextCursor == nil)
  }
}

extension MailReaderTests {
  @Test func namedTextPartsNeverBecomeBodyText() async throws {
    let f = try await Fixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let page = try await f.reader.page(f.full)
    let key = try #require(page.records.first?.rawRecordKey)
    for parameter in [
      "(file) name=report.txt", "name (file) = report.txt", "NAME = report.txt",
      "name*=utf-8''report.txt", "name*0*=utf-8''report; name*1=.txt",
      "filename* = utf-8''report.txt", "\n\tname\t= \"report.txt\"",
    ] {
      try f.write("Content-Type: text/plain; \(parameter)\n\nAttachment only")
      #expect(try await f.lookup(key) == nil)
      try f.write(
        """
        Content-Type: multipart/mixed; boundary=parts

        --parts
        Content-Type: text/html; charset=utf-8

        <p>Message body</p>
        --parts
        Content-Type: text/plain; \(parameter)
        Content-Disposition: inline

        Attachment only
        --parts--
        """)
      #expect(try await f.lookup(key) == "Message body")
    }
  }

  @Test func lateMailboxIsDiscoverableAndRemainsScoped() async throws {
    let f = try await Fixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    try ReaderFixture.database(
      f.index,
      """
      WITH RECURSIVE boxes(n) AS (VALUES(6) UNION ALL SELECT n+1 FROM boxes WHERE n<254)
      INSERT INTO mailboxes SELECT n,'imap://AAAAAAAA-0000-4000-8000-000000000001/Box'||n FROM boxes;
      UPDATE messages SET mailbox=254 WHERE ROWID=12345;
      """)
    let boxes = try await f.reader.resources()
    #expect(boxes.count == 251)
    let last = try #require(boxes.first { $0.title.hasSuffix(" · Box254") })
    let request = ReaderFixture.request(.mail, ids: [last.id], full: true)
    #expect(await f.reader.status(for: request.selection) == .authorized)
    let result = try await f.reader.page(request)
    #expect(result.records.count == 1)
    let key = try #require(result.records.first?.rawRecordKey)
    #expect(try await f.reader.read(rawRecordKey: key, request: request)?.resourceID == last.id)
    #expect(try await f.reader.read(rawRecordKey: key, request: f.full) == nil)
    let allowed = ReaderFixture.request(.mail, ids: Set(boxes.suffix(250).map(\.id)))
    #expect(try await f.reader.page(allowed).records.contains { $0.resourceID == last.id })
    let oversized = ReaderFixture.request(.mail, ids: Set(boxes.map(\.id)))
    await #expect(throws: ReaderError.tooLarge) { try await f.reader.page(oversized) }
  }

  @Test func excessiveMailboxListNeverLooksCompleteOrInvalidatesAnEarlyGrant() async throws {
    let f = try await Fixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    try ReaderFixture.database(
      f.index,
      """
      WITH RECURSIVE boxes(n) AS (VALUES(6) UNION ALL SELECT n+1 FROM boxes WHERE n<4001)
      INSERT INTO mailboxes SELECT n,'bogus://ignored/'||n FROM boxes;
      """)
    await #expect(throws: ReaderError.tooLarge) { _ = try await f.reader.resources() }
    #expect(try await f.reader.page(f.full).records.count == 2)
  }
}

extension MailReaderTests {
  @Test func queuedMailChecksOnlyTheBodyItUses() async throws {
    let f = try await Fixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    try f.write("Content-Type: text/plain\r\n\r\nApproved")
    let list = MCPAuthorizationChecks()
    let page = try await MCPReadBudget.$checks.withValue(list) { try await f.reader.page(f.full) }
    let key = try #require(page.records.first?.rawRecordKey)
    let detail = MCPAuthorizationChecks()
    let text = try await MCPReadBudget.$checks.withValue(detail) { try await f.lookup(key) }
    #expect(text?.contains("Approved") == true)
    try await detail.verify()
    try FileManager.default.removeItem(at: f.file)
    try await list.verify()
    await #expect(throws: MCPErrorPayload.serviceUnavailable()) { try await detail.verify() }
  }

  @Test func moveWhileQueuedWithholdsListAndBody() async throws {
    let f = try await Fixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    try f.write("Content-Type: text/plain\r\n\r\nApproved")
    let listChecks = MCPAuthorizationChecks()
    let page = try await MCPReadBudget.$checks.withValue(listChecks) {
      try await f.reader.page(ReaderFixture.request(.mail, ids: [f.inbox]))
    }
    let key = try #require(page.records.first?.rawRecordKey)
    let bodyChecks = MCPAuthorizationChecks()
    let body = try await MCPReadBudget.$checks.withValue(bodyChecks) {
      try await f.lookup(key)
    }
    #expect(body?.contains("Approved") == true)
    try await listChecks.verify()
    try await bodyChecks.verify()

    try ReaderFixture.database(f.index, "UPDATE messages SET mailbox=2 WHERE ROWID=12345")
    #expect(try await f.reader.resources().count == 2)
    for checks in [listChecks, bodyChecks] {
      await #expect(throws: MCPErrorPayload.serviceUnavailable()) { try await checks.verify() }
    }
    let freshChecks = MCPAuthorizationChecks()
    let fresh = try await MCPReadBudget.$checks.withValue(freshChecks) {
      try await f.reader.page(f.full)
    }
    #expect(fresh.records.count == 1)
    try await freshChecks.verify()
  }
}

extension MailReaderTests {
  @Test func queuedBodyRequiresOneUnambiguousLocation() async throws {
    let f = try await Fixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    try f.write("Content-Type: text/plain\r\n\r\nApproved")
    let page = try await f.reader.page(f.full)
    let key = try #require(page.records.first?.rawRecordKey)
    let queued = MCPAuthorizationChecks()
    let text = try await MCPReadBudget.$checks.withValue(queued) { try await f.lookup(key) }
    #expect(text == "Approved")
    try await queued.verify()
    let copy = f.store.appendingPathComponent("\(UUID().uuidString)/Data/2/1/Messages/12345.emlx")
    try FileManager.default.createDirectory(
      at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: f.file, to: copy)
    await #expect(throws: MCPErrorPayload.serviceUnavailable()) { try await queued.verify() }
    #expect(try await f.lookup(key) == nil)
  }

  @Test func unknownMailGrantsDoNotAuthorizeReadback() async throws {
    let f = try await Fixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let page = try await f.reader.page(f.full)
    let key = try #require(page.records.first?.rawRecordKey)
    let mixed = ReaderFixture.request(.mail, ids: [f.inbox], fields: ["unknown"], full: true)
    #expect(await f.reader.status(for: mixed.selection) == .restricted)
    await #expect(throws: MCPErrorPayload.sourceDenied()) { try await f.reader.page(mixed) }
    #expect(try await f.reader.read(rawRecordKey: key, request: mixed) == nil)
  }

  @Test(arguments: [
    "PRAGMA user_version = 999",
    "ALTER TABLE mailboxes ADD COLUMN privacy_state INTEGER DEFAULT 1",
    "ALTER TABLE subjects ADD COLUMN sensitivity_level INTEGER DEFAULT 1",
    "ALTER TABLE message_global_data ADD COLUMN is_revoked INTEGER DEFAULT 1",
    "ALTER TABLE addresses ADD COLUMN is_confidential INTEGER DEFAULT 1",
    "ALTER TABLE messages ADD COLUMN tombstone INTEGER DEFAULT 1",
    "ALTER TABLE subjects RENAME TO old; CREATE TABLE subjects(ROWID INTEGER, subject TEXT); INSERT INTO subjects SELECT * FROM old",
  ])
  func unverifiedEnvelopeLayout(sql: String) async throws {
    let f = try await Fixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    try ReaderFixture.database(f.index, sql)
    #expect(await f.reader.status(for: f.full.selection) == .restricted)
    await #expect(throws: ReaderError.unsupported) { try await f.reader.page(f.full) }
  }

  @Test func invalidDatesAndOversizedFieldsDoNotBlockOtherMail() async throws {
    let f = try await Fixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    try ReaderFixture.database(
      f.index,
      """
      INSERT INTO subjects VALUES(4,hex(zeroblob(800000)));
      INSERT INTO messages VALUES (100,1,0,1,1,1,0,0,0,0),(101,1,1700000000000,1,1,1,0,0,0,0);
      WITH RECURSIVE records(n) AS (SELECT 102 UNION ALL SELECT n+1 FROM records WHERE n<120)
      INSERT INTO messages SELECT n,1,1800000000,4,1,1,0,0,0,0 FROM records;
      """)
    let page = try await f.reader.page(f.full)
    #expect(page.records.count == 2)
    #expect(page.nextCursor == nil)
  }
}
