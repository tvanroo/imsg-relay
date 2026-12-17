import Foundation
import IMsgCore
import IMsgRelayCore
import SQLite
import Testing

@testable import RelayReadModel

@Suite("Messages response scope")
struct MessagesResponseTests {
  private final class Library {
    let folder: URL
    let db: Connection
    let store: MessageStore
    let adapter: MessagesSourceAdapter
    let config: RelayConfigStore

    init() throws {
      folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("mcp-message-fixture-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let path = folder.appendingPathComponent("test.sqlite").path
      let config = RelayConfigStore(fileURL: folder.appendingPathComponent("config.json"))
      self.config = config
      db = try Connection(path)
      try db.execute(
        """
        CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT);
        CREATE TABLE chat (ROWID INTEGER PRIMARY KEY, chat_identifier TEXT, guid TEXT,
          display_name TEXT, service_name TEXT);
        CREATE TABLE chat_handle_join (chat_id INTEGER, handle_id INTEGER);
        CREATE TABLE message (ROWID INTEGER PRIMARY KEY, handle_id INTEGER, text TEXT, guid TEXT,
          associated_message_guid TEXT, associated_message_type INTEGER,
          date INTEGER, is_from_me INTEGER, service TEXT, date_edited INTEGER, date_retracted INTEGER);
        CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER, message_date INTEGER);
        CREATE TABLE message_attachment_join (message_id INTEGER, attachment_id INTEGER);
        INSERT INTO handle VALUES (1, '+15550100101'), (2, '+15550100202');
        INSERT INTO chat VALUES (1, 'test-chat', 'g-chat', '', 'RCS');
        INSERT INTO chat_handle_join VALUES (1, 1);
        INSERT INTO message VALUES
          (1, 1, 'Juniper rehearsal', 'm-one', NULL, 0, 750000010000000000, 0, 'RCS', 0, 0),
          (2, 1, 'Coffee delivery', 'm-two', NULL, 0, 750000005000000000, 1, 'RCS', 0, 0);
        INSERT INTO chat_message_join VALUES
          (1, 1, 750000010000000000),
          (1, 2, 750000005000000000);
        """)
      let store = try MessageStore(path: path)
      self.store = store
      adapter = MessagesSourceAdapter(
        storeProvider: { store },
        configProvider: { MessageProjectionHelper.liveConfig(config) })
    }

    deinit { try? FileManager.default.removeItem(at: folder) }
  }

  @Test(arguments: [
    "UPDATE message SET text = 'Changed' WHERE ROWID = 1",
    "UPDATE message SET guid = 'm-new' WHERE ROWID = 1",
    "UPDATE message SET date_edited = 750000020000000000 WHERE ROWID = 1",
    "UPDATE message SET date_retracted = 750000020000000000 WHERE ROWID = 1",
    "DELETE FROM message WHERE ROWID = 1",
    "DELETE FROM chat_message_join WHERE message_id = 1",
    "DELETE FROM chat",
    "UPDATE chat SET guid = 'different-chat'",
    "INSERT INTO chat_handle_join VALUES (1, 2)",
  ])
  func staleRecordsAreRejected(change: String) async throws {
    let fixture = try Library()
    let first = try await fixture.adapter.listEligibleMessages(limitHint: .max)
    #expect(first.count == 2)
    let record = try #require(first.first)
    #expect(record.title == "test-chat")
    #expect(record.rawRecordKey == "1:1")
    let matches = try await fixture.adapter.searchEligibleMessages(
      query: "Juniper", limitHint: .max)
    #expect(matches == [record])
    let exact = try await fixture.adapter.readEligibleMessage(matching: .exact("1:1"))
    #expect(exact == record)
    try await fixture.adapter.verify(first)
    try fixture.db.execute("UPDATE message SET text = 'Other' WHERE ROWID = 2")
    try await fixture.adapter.verify([record])
    try fixture.db.execute(change)
    await #expect(throws: MCPErrorPayload.itemUnavailable()) {
      try await fixture.adapter.verify([record])
    }
  }

  @Test func filtersAndMissingConversations() async throws {
    let fixture = try Library()
    let rows = try await fixture.adapter.listEligibleMessages(limitHint: 2)
    try fixture.config.save(RelayConfig(excludedChatIdentifiers: ["test-chat"]))
    await #expect(throws: MCPErrorPayload.itemUnavailable()) {
      try await fixture.adapter.verify(rows)
    }
    try fixture.config.save(RelayConfig(excludedHandles: ["+15550100101"]))
    try fixture.db.execute("DELETE FROM chat_handle_join")
    let missing = try await fixture.adapter.readEligibleMessage(matching: .exact("1:2"))
    #expect(missing == nil)
    try fixture.config.save(RelayConfig())
    try fixture.db.execute("DELETE FROM chat")
    let results = try await fixture.adapter.searchEligibleMessages(query: "Juniper", limitHint: 2)
    #expect(results.isEmpty)
    let orphan = try await fixture.adapter.readEligibleMessage(matching: .exact("1:1"))
    #expect(orphan == nil)
  }

  @Test func participantQueryFailureStopsRead() async throws {
    let fixture = try Library()
    try fixture.db.execute("DROP TABLE chat_handle_join")
    await #expect(throws: MCPErrorPayload.serviceUnavailable()) {
      try await fixture.adapter.readEligibleMessage(matching: .exact("1:2"))
    }
    await #expect(throws: MCPErrorPayload.serviceUnavailable()) {
      try await fixture.adapter.searchEligibleMessages(query: "Coffee", limitHint: 2)
    }
    await #expect(throws: MCPErrorPayload.serviceUnavailable()) {
      try await fixture.adapter.listEligibleMessages(limitHint: 2)
    }
  }

  @Test func rejectMalformedKeysAndAmbiguousAllowedChats() async throws {
    let fixture = try Library()
    for value in ["1:-9223372036854775808", "1:0", "1:+1", "1:01", "1:1:", "+1:1", "0:1"] {
      let result = try await fixture.adapter.readEligibleMessage(matching: .exact(value))
      #expect(result == nil)
    }
    try fixture.config.save(
      RelayConfig(filterMode: .allowlist, includedChatIdentifiers: ["test-chat"]))
    let records = try await fixture.adapter.listEligibleMessages(limitHint: 2)
    #expect(records.count == 2)
    try fixture.db.execute("INSERT INTO chat VALUES (2, ' Test-Chat ', 'alt', 'other', 'SMS')")
    await #expect(throws: MCPErrorPayload.itemUnavailable()) {
      try await fixture.adapter.verify(records)
    }
  }

  @Test func deadlineAndLockRecovery() async throws {
    let fixture = try Library()
    let store = fixture.store
    await #expect(throws: MCPErrorPayload.serviceUnavailable()) {
      try await MCPReadBudget.$deadline.withValue(.now) {
        try await fixture.adapter.listEligibleMessages(limitHint: 2)
      }
    }
    #expect(throws: (any Error).self) {
      try store.withReadDeadline(.now.advanced(by: .milliseconds(5))) {
        Thread.sleep(forTimeInterval: 0.02)
        return try store.maxRowID()
      }
    }
    try fixture.db.execute("BEGIN EXCLUSIVE")
    let start = ContinuousClock.now
    await #expect(throws: MCPErrorPayload.serviceUnavailable()) {
      try await fixture.adapter.listEligibleMessages(limitHint: 2)
    }
    try fixture.db.execute("ROLLBACK")
    #expect(start.duration(to: .now) < .seconds(2))
    let records = try await fixture.adapter.listEligibleMessages(limitHint: 2)
    #expect(records.count == 2)
    try await fixture.adapter.verify(records)
    #expect(try store.maxRowID() == 2)
  }

  @Test func unreadableConfigAndFilterChangeDuringRead() async throws {
    let fixture = try Library()
    let config = fixture.config
    let store = fixture.store
    let adapter = MessagesSourceAdapter(
      storeProvider: {
        try config.save(RelayConfig(excludedChatIdentifiers: ["test-chat"]))
        return store
      },
      configProvider: { MessageProjectionHelper.liveConfig(config) })
    await #expect(throws: MCPErrorPayload.itemUnavailable()) {
      try await adapter.readEligibleMessage(matching: .exact("1:1"))
    }
    try Data("broken".utf8).write(to: fixture.folder.appendingPathComponent("config.json"))
    await #expect(throws: MCPErrorPayload.sourceDenied()) {
      try await fixture.adapter.listEligibleMessages(limitHint: 1)
    }
  }

  @Test func scopeCancellation() async throws {
    let fixture = try Library()
    let adapter = fixture.adapter
    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await adapter.searchEligibleMessages(query: "Juniper", limitHint: 1)
    }
    await #expect(throws: CancellationError.self) { try await task.value }
  }
}

extension MessagesResponseTests {
  private struct Policy: MCPPolicyProviding {
    let value = MCPPolicySnapshot(local: [.messages, .contacts], remote: [.messages, .contacts])
    func snapshot() -> MCPPolicySnapshot { value }
    func freshSnapshot() -> MCPPolicySnapshot { value }
  }

  @Test(arguments: [false, true])
  func queuedServiceRejectsChangedMessagesAndFilters(remote: Bool) async throws {
    let fixture = try Library()
    let empty = InMemoryFixtureReadBackend()
    let caller: MCPCallerKind =
      remote
      ? .remote(grantID: "synthetic", approvedSources: [.messages], previewAllowed: false) : .local
    let service = LiveReadModelService(
      policyStore: Policy(), tccChecker: StaticTCCAuthorizationChecker(), messages: fixture.adapter,
      photos: empty, notes: empty, voiceMemos: empty, contacts: empty)
    let checks = MCPAuthorizationChecks()
    let (verify, id) = try await MCPReadBudget.$checks.withValue(checks) {
      let verify = service.makeReturnCheck(caller: caller)
      let page = try await service.searchItems(
        source: .messages, query: "Juniper", limit: 1, cursor: nil, caller: caller)
      let item = try #require(page.items.first)
      return (verify, item.id)
    }
    try await verify()
    try fixture.db.execute("UPDATE message SET text='unrelated' WHERE ROWID=2")
    try await verify()
    try fixture.config.save(RelayConfig(excludedChatIdentifiers: ["test-chat"]))
    await #expect(throws: MCPErrorPayload.serviceUnavailable()) { try await verify() }
    try fixture.config.save(RelayConfig())
    let detailCheck = try await MCPReadBudget.$checks.withValue(MCPAuthorizationChecks()) {
      let verify = service.makeReturnCheck(caller: caller)
      _ = try await service.readItem(source: .messages, id: id, caller: caller)
      return verify
    }
    try await detailCheck()
    try fixture.db.execute("UPDATE message SET text='edited' WHERE ROWID=1")
    await #expect(throws: MCPErrorPayload.serviceUnavailable()) { try await detailCheck() }
  }
}
