import Foundation
import IMsgCore
import RelayCore
import SQLite
import SQLite3
import Testing
import os

@testable import IMsgRelayCore

@Suite("Google account delivery isolation")
struct MultiAccountIntegrationTests {
  @Test(
    "One selected conversation keeps its Gmail thread when transport changes, including catch-up")
  func transportHandoff() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let home = try fixture.account("home", wholeChat: true)
    try await home.service.startFromNow()
    do {
      try fixture.insert(2)
      try fixture.insert(3, service: "RCS")
      try fixture.insert(4, service: "RCS", chat: 2)
      try await eventually { try home.state.lastProcessedRowID() == 4 }
      await home.service.stop()
      try fixture.insert(5, service: "SMS")
      try fixture.insert(6, service: "RCS")
      await home.service.start()
      try await eventually { try home.state.lastProcessedRowID() == 6 }
    } catch {
      await home.service.stop()
      throw error
    }
    await home.service.stop()
    let deliveries = await home.gmail.deliveries
    #expect(deliveries.map(\.guid) == ["test-2", "test-3", "test-5", "test-6"])
    #expect(deliveries.map(\.thread) == [nil, "home-1", "home-1", "home-1"])
  }

  @Test("Manual actions cannot bypass disabled Google sources")
  func manualSourceRestrictions() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let home = try fixture.account("home")
    let service = home.service
    await #expect(throws: RelaySourceError.contactsDisabled) {
      try await service.runContactSync(dryRun: false)
    }
    await service.updateConfig(GoogleDestination.defaultConfig)
    await #expect(throws: RelaySourceError.messagesDisabled) {
      try await service.runBackfill(since: Date(timeIntervalSince1970: 0))
    }
    #expect(try home.state.activeBackfillJob() == nil)
    #expect(try home.state.lastProcessedRowID() == nil)
    #expect(await home.gmail.deliveries.isEmpty)
  }

  @Test("Two live watchers scope delivery, pause and thread IDs to their own accounts")
  func independentDelivery() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let work = try fixture.account("work")
    let home = try fixture.account("home")

    try await work.service.startFromNow()
    try await home.service.startFromNow()
    do {
      try fixture.insertTraffic()
      try await eventually {
        try work.state.lastProcessedRowID() == 5 && home.state.lastProcessedRowID() == 5
      }
      await home.service.setPaused(true)
      try fixture.insert(6)
      try await eventually { try work.state.lastProcessedRowID() == 6 }
      #expect(try home.state.lastProcessedRowID() == 5)
      #expect(try !home.state.isMessageRelayed(guid: "test-6"))

      // Resuming a configured account must catch up on eligible rows from its own checkpoint.
      await home.service.stop()
      await home.service.start()
      try fixture.insert(7)
      try await eventually {
        try work.state.lastProcessedRowID() == 7 && home.state.lastProcessedRowID() == 7
      }
    } catch {
      await work.service.stop()
      await home.service.stop()
      throw error
    }
    await work.service.stop()
    await home.service.stop()

    let primary = await work.gmail.deliveries
    let secondary = await home.gmail.deliveries
    #expect(primary.map(\.guid) == ["test-2", "test-3", "test-4", "test-5", "test-6", "test-7"])
    #expect(secondary.map(\.guid) == ["test-2", "test-5", "test-6", "test-7"])
    #expect(primary.map(\.thread) == [nil, "work-1", nil, "work-1", "work-1", "work-1"])
    #expect(secondary.map(\.thread) == [nil, "home-1", "home-1", "home-1"])
    #expect(try work.state.threadState(for: "selected")?.currentGmailThreadID == "work-1")
    #expect(try home.state.threadState(for: "selected")?.currentGmailThreadID == "home-1")
    #expect(try home.state.threadState(for: "other") == nil)
    #expect(try home.state.statsSnapshot().totalRelayedMessages == 4)
  }

  @Test("A failed import holds only its own cursor and a restart retries only the missing GUID")
  func failureAndRestart() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let work = try fixture.account("work")
    let home = try fixture.account("home", failing: "test-2")
    try work.state.setLastProcessedRowID(1)
    try home.state.setLastProcessedRowID(1)
    try fixture.insertTraffic()
    await work.service.start()
    await home.service.start()
    do {
      try await eventually {
        try work.state.lastProcessedRowID() == 5 && home.state.isMessageRelayed(guid: "test-5")
      }
    } catch {
      await work.service.stop()
      await home.service.stop()
      throw error
    }
    await work.service.stop()
    await home.service.stop()
    #expect(try work.state.isMessageRelayed(guid: "test-2"))
    #expect(try !home.state.isMessageRelayed(guid: "test-2"))
    #expect(try home.state.lastProcessedRowID() == 1)
    let beforeRestart = await home.gmail.deliveries
    #expect(beforeRestart.map(\.guid) == ["test-5"])

    let reopened = try fixture.account("home")
    await reopened.service.start()
    do {
      try await eventually { try reopened.state.lastProcessedRowID() == 5 }
    } catch {
      await reopened.service.stop()
      throw error
    }
    await reopened.service.stop()
    let replayed = await reopened.gmail.deliveries
    #expect(replayed.map(\.guid) == ["test-2"])
    #expect(replayed.map(\.thread) == ["home-1"])
    #expect(try reopened.state.statsSnapshot().totalRelayedMessages == 2)
    #expect(try work.state.statsSnapshot().totalRelayedMessages == 4)
  }

  private func eventually(_ ready: () throws -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while try !ready() {
      try #require(ContinuousClock.now < deadline, "Timed out waiting for the synthetic watcher")
      try await Task.sleep(for: .milliseconds(20))
    }
  }

  struct Fixture {
    let directory: URL
    let writer: Connection

    init() throws {
      directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      writer = try Connection(directory.appendingPathComponent("chat.db").path)
      writer.busyTimeout = 5
      writer.usesExtendedErrorCodes = true
      // Exercise the same WAL snapshot isolation used by the Messages database. Each
      // account has its own read-only connection while the synthetic writer commits.
      let journal = try writer.scalar("PRAGMA journal_mode = WAL") as? String
      try #require(journal?.lowercased() == "wal")
      try writer.execute(
        """
        CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT, service TEXT);
        CREATE TABLE chat (ROWID INTEGER PRIMARY KEY, chat_identifier TEXT, guid TEXT,
                           display_name TEXT, service_name TEXT);
        CREATE TABLE message (ROWID INTEGER PRIMARY KEY, handle_id INTEGER, text TEXT, guid TEXT,
                              associated_message_guid TEXT, associated_message_type INTEGER DEFAULT 0,
                              date INTEGER, is_from_me INTEGER, service TEXT);
        CREATE TABLE chat_handle_join (chat_id INTEGER, handle_id INTEGER);
        CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER);
        CREATE TABLE attachment (ROWID INTEGER PRIMARY KEY, guid TEXT, filename TEXT, mime_type TEXT,
                                 transfer_name TEXT, total_bytes INTEGER, is_outgoing INTEGER);
        CREATE TABLE message_attachment_join (message_id INTEGER, attachment_id INTEGER);
        INSERT INTO handle VALUES (1, 'sender@example.com', 'iMessage');
        INSERT INTO chat VALUES (1, 'selected', 'c1', 'Selected', 'iMessage'),
                                (2, 'other', 'c2', 'Other', 'iMessage');
        INSERT INTO chat_handle_join VALUES (1, 1), (2, 1);
        """)
      try insert(1)
    }

    func cleanUp() {
      try? FileManager.default.removeItem(at: directory)
    }

    func insertTraffic() throws {
      try insert(2)
      try insert(3, service: "SMS")
      try insert(4, chat: 2)
      try insert(5)
    }

    func insert(_ row: Int64, service: String = "iMessage", chat: Int64 = 1) throws {
      try writer.run("BEGIN DEFERRED TRANSACTION")
      do {
        try writer.run(
          """
          INSERT INTO message (ROWID, handle_id, text, guid, date, is_from_me, service)
          VALUES (?, 1, 'Synthetic test message', ?, ?, 0, ?)
          """, row, "test-\(row)", 800_000_000_000_000_000 + row, service)
        try writer.run("INSERT INTO chat_message_join VALUES (?, ?)", chat, row)
        try writer.run("COMMIT TRANSACTION")
      } catch {
        // SQLite can roll back automatically on an I/O failure. Preserve the original
        // error even if cleanup of a still-active transaction also fails.
        if sqlite3_get_autocommit(writer.handle) == 0 {
          do {
            try writer.run("ROLLBACK TRANSACTION")
          } catch {
            Issue.record(error)
          }
        }
        throw error
      }
    }

    func account(_ name: String, failing: String? = nil, wholeChat: Bool = false) throws -> (
      service: RelayService, state: RelayStore, gmail: Mailbox
    ) {
      let state = try RelayStore(path: directory.appendingPathComponent("\(name).sqlite").path)
      let gmail = Mailbox(name: name, failing: failing)
      var config = name == "home" ? GoogleDestination.defaultConfig : RelayConfig()
      config.userEmail = "\(name)@example.com"
      config.oauthClientID = name
      config.rootLabel = name
      config.relayIMessages = true
      if wholeChat { config.setMessagesEnabled(true) }
      config.includedChatIdentifiers = ["selected"]
      config.sameSenderBatchWindowSeconds = 0
      config.enableContactEnrichmentSync = false
      let service = RelayService(
        messageStore: try MessageStore(path: directory.appendingPathComponent("chat.db").path),
        relayStore: state, gmailClient: gmail, peopleClient: NoContacts(),
        contactsDirectory: InMemoryContactsDirectory(cards: []), config: config)
      return (service, state, gmail)
    }
  }

  actor Mailbox: GmailAPIClient {
    struct Delivery: Sendable {
      let guid: String
      let thread: String?
    }

    let name: String
    let failing: String?
    var deliveries: [Delivery] = []

    init(name: String, failing: String?) {
      self.name = name
      self.failing = failing
    }

    func ensureLabels(names: [String], clientID: String) async throws -> [String: String] {
      #expect(clientID == name)
      return Dictionary(uniqueKeysWithValues: names.map { ($0, "label-\($0)") })
    }

    func importMessage(rawMime: Data, labelIDs: [String], threadID: String?, clientID: String)
      async throws -> GmailImportResult
    {
      let headers = String(decoding: rawMime, as: UTF8.self).components(separatedBy: "\r\n")
      let prefix = "X-IMsg-GUID: "
      let line = try #require(headers.first { $0.hasPrefix(prefix) })
      let guid = String(line.dropFirst(prefix.count))
      #expect(clientID == name)
      #expect(labelIDs.contains("label-\(name)"))
      #expect(headers.contains { $0.hasPrefix("To: ") && $0.contains("\(name)@example.com") })
      if guid == failing { throw GmailClientError.httpError(503, "Synthetic outage") }
      deliveries.append(Delivery(guid: guid, thread: threadID))
      return GmailImportResult(messageID: guid, threadID: threadID ?? "\(name)-\(deliveries.count)")
    }
  }

  struct NoContacts: PeopleAPIClient {
    var readOnlyFixture: [GooglePersonRecord]? = nil

    private func unexpected<T>() throws -> T {
      Issue.record("Messages-only routing called Google Contacts")
      throw PeopleClientError.invalidResponse
    }
    func listConnections(clientID: String) async throws -> [GooglePersonRecord] {
      if let readOnlyFixture { return readOnlyFixture }
      return try unexpected()
    }
    func ensureContactGroup(name: String, clientID: String) async throws -> String {
      try unexpected()
    }
    func appendContactValues(
      person: GooglePersonRecord, newPhones: [String], newEmails: [String], clientID: String
    ) async throws -> GooglePersonRecord {
      try unexpected()
    }
    func removeSyntheticAliases(
      person: GooglePersonRecord, aliasesToRemove: [String], clientID: String
    ) async throws -> GooglePersonRecord {
      try unexpected()
    }
    func createContact(
      givenName: String?, familyName: String?, fullName: String, phones: [String],
      emails: [String], groupResourceName: String?, clientID: String
    ) async throws -> GooglePersonRecord {
      try unexpected()
    }
  }
}

extension MultiAccountIntegrationTests {
  @Test(
    "Dry run keeps the first-enable baseline through a skipped row and replays under current filters",
    arguments: [false, true])
  func dryRunCursor(changeFilter: Bool) async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let ledger = try RelayStore(path: ":memory:")
    let gmail = Mailbox(name: "home", failing: nil)
    var settings = GoogleDestination.defaultConfig
    settings.userEmail = "home@example.com"
    settings.oauthClientID = "home"
    settings.rootLabel = "home"
    settings.setMessagesEnabled(true)
    settings.sameSenderBatchWindowSeconds = 0
    settings.includedChatIdentifiers = ["selected"]
    settings.dryRun = true
    let observed = OSAllocatedUnfairLock(initialState: [RelayActivityEvent.Level]())
    let service = RelayService(
      messageStore: try MessageStore(
        path: fixture.directory.appendingPathComponent("chat.db").path),
      relayStore: ledger, gmailClient: gmail, peopleClient: NoContacts(),
      contactsDirectory: InMemoryContactsDirectory(cards: []), config: settings
    ) { event in
      if event.level == .relayed || event.level == .skipped {
        observed.withLock { $0.append(event.level) }
      }
    }
    await service.start()
    do {
      // Row 1 predates activation. The first start must still establish that baseline.
      try await eventually { try ledger.lastProcessedRowID() == 1 }
      try fixture.insert(2)
      try fixture.insert(3, chat: 2)
      try await eventually { observed.withLock { $0 == [.relayed, .skipped] } }
      // Synchronize with the actor after the skip notification and its checkpoint.
      if changeFilter { await service.setPaused(true) }
      let before = await service.runningState()
      #expect(before.paused == changeFilter)
      #expect(try ledger.lastProcessedRowID() == 1)
      #expect(await gmail.deliveries.isEmpty)
      #expect(try ledger.statsSnapshot().totalRelayedMessages == 0)

      settings.dryRun = false
      if changeFilter { settings.includedChatIdentifiers = ["other"] }
      await service.updateConfig(settings)
      if changeFilter {
        await service.handleSystemWake()
        let paused = await service.runningState()
        #expect(paused.paused)
        #expect(try ledger.lastProcessedRowID() == 1)
        #expect(await gmail.deliveries.isEmpty)
        await service.setPaused(false)
      }
      try await eventually { try ledger.lastProcessedRowID() == 3 }
    } catch {
      await service.stop()
      throw error
    }
    await service.stop()
    let delivered = await gmail.deliveries
    #expect(delivered.map(\.guid) == [changeFilter ? "test-3" : "test-2"])
  }

  @Test("The last route restriction must clear and manual pause must be resumed before replay")
  func routeReopenRespectsPause() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let account = try fixture.account("home", wholeChat: true)
    let service = account.service
    var settings = await service.config
    let route = CopyRoute(from: .messages, to: .google("home"))
    var routes = MultiRelayConfig(messagesGmailEnabled: true)
    try await service.startFromNow()
    do {
      await service.setPaused(true)
      routes.routePolicy.sourceRefusals.insert(route)
      routes.routePolicy.destinationRefusals.insert(route)
      await service.updateConfig(settings.limitedByRoutes(routes, accountID: "home"))
      try fixture.insert(2)
      try fixture.insert(3, chat: 2)
      settings.includedChatIdentifiers = ["other"]
      routes.routePolicy.sourceRefusals.remove(route)
      await service.updateConfig(settings.limitedByRoutes(routes, accountID: "home"))
      let stillBlocked = await service.config
      #expect(!stillBlocked.hasMessageSource)
      routes.routePolicy.destinationRefusals.remove(route)
      await service.updateConfig(settings.limitedByRoutes(routes, accountID: "home"))
      await service.handleSystemWake()
      let state = await service.runningState()
      #expect(state.paused)
      #expect(try account.state.lastProcessedRowID() == 1)
      #expect(await account.gmail.deliveries.isEmpty)
      await service.setPaused(false)
      try await eventually { try account.state.lastProcessedRowID() == 3 }
    } catch {
      await service.stop()
      throw error
    }
    await service.stop()
    let delivered = await account.gmail.deliveries
    #expect(delivered.map(\.guid) == ["test-3"])
  }
}
