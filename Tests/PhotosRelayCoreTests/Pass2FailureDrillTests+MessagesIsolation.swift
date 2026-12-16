import Foundation
import IMsgCore
import SQLite
import Testing

@testable import IMsgRelayCore
@testable import PhotosRelayCore
@testable import RelayCore

private actor DrillMockGmailClient: GmailAPIClient {
  func ensureLabels(names: [String], clientID: String) async throws -> [String: String] {
    Dictionary(uniqueKeysWithValues: names.map { ($0, "lbl_\($0)") })
  }

  func importMessage(rawMime: Data, labelIDs: [String], threadID: String?, clientID: String)
    async throws -> GmailImportResult
  {
    GmailImportResult(messageID: "m-\(UUID().uuidString.prefix(6))", threadID: threadID ?? "t-1")
  }
}

private actor DrillMockPeopleClient: PeopleAPIClient {
  func listConnections(clientID: String) async throws -> [GooglePersonRecord] { [] }
  func ensureContactGroup(name: String, clientID: String) async throws -> String {
    "contactGroups/1"
  }
  func appendContactValues(
    person: GooglePersonRecord,
    newPhones: [String],
    newEmails: [String],
    clientID: String
  ) async throws -> GooglePersonRecord {
    person
  }
  func removeSyntheticAliases(
    person: GooglePersonRecord,
    aliasesToRemove: [String],
    clientID: String
  ) async throws -> GooglePersonRecord {
    person
  }
  func createContact(
    givenName: String?,
    familyName: String?,
    fullName: String,
    phones: [String],
    emails: [String],
    groupResourceName: String?,
    clientID: String
  ) async throws -> GooglePersonRecord {
    GooglePersonRecord(
      resourceName: "people/1", etag: "1", displayName: fullName, emails: emails, phones: phones)
  }
}

extension Pass2FailureDrillTests {
  @Test("Drill 5: Photos TCC denied does not interrupt Messages -> Gmail pipeline")
  func photosDeniedKeepsMessagesAlive() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    // Create minimal Messages chat.db SQLite fixture
    let chatDB = temp.appendingPathComponent("chat.db")
    let rawDB = try Connection(chatDB.path)
    try rawDB.execute(
      """
      CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT, service TEXT);
      CREATE TABLE chat (ROWID INTEGER PRIMARY KEY, chat_identifier TEXT, guid TEXT, display_name TEXT, service_name TEXT);
      CREATE TABLE message (
        ROWID INTEGER PRIMARY KEY, handle_id INTEGER, text TEXT, guid TEXT,
        associated_message_guid TEXT, associated_message_type INTEGER DEFAULT 0,
        date INTEGER, is_from_me INTEGER, service TEXT
      );
      CREATE TABLE chat_handle_join (chat_id INTEGER, handle_id INTEGER);
      CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER, message_date INTEGER DEFAULT 0);
      CREATE TABLE attachment (
        ROWID INTEGER PRIMARY KEY, guid TEXT, filename TEXT, mime_type TEXT,
        transfer_name TEXT, total_bytes INTEGER, is_outgoing INTEGER
      );
      CREATE TABLE message_attachment_join (message_id INTEGER, attachment_id INTEGER);
      """)

    let msgStore = try MessageStore(path: chatDB.path)
    let relayStore = try RelayStore(path: ":memory:")
    let contactsDir = InMemoryContactsDirectory(cards: [])
    let relayConfig = RelayConfig(
      userEmail: "user@example.com",
      oauthClientID: "test-client",
      enableContactEnrichmentSync: false
    )
    let relayService = RelayService(
      messageStore: msgStore,
      relayStore: relayStore,
      gmailClient: DrillMockGmailClient(),
      peopleClient: DrillMockPeopleClient(),
      contactsDirectory: contactsDir,
      config: relayConfig
    )
    let messagesPipeline = MessagesGmailPipeline(
      relayService: relayService,
      statsProvider: { try? relayStore.statsSnapshot() },
      serviceFactory: { relayService }
    )

    let fi = FaultInjector(simulatePhotosAccessDenied: true)
    let lib = MockPhotosLibraryProvider(authState: .denied, faultInjector: fi)
    let photosPipeline = PhotosRelayPipeline(
      library: lib,
      inventoryStore: try PhotosInventoryStore(path: ":memory:"),
      journal: try PublicationJournal(path: ":memory:"),
      stagingManager: StagingManager(rootURL: temp.appendingPathComponent("Staging")),
      primaryDestination: AtomicFilesystemDestination(
        id: "nas", name: "NAS", rootURL: temp.appendingPathComponent("Archive")),
      config: PhotosPipelineConfig(enabled: true),
      faultInjector: fi
    )

    let supervisor = PipelineSupervisor()
    await supervisor.register(messagesPipeline)
    await supervisor.register(photosPipeline)
    await supervisor.startAll()
    try? await Task.sleep(nanoseconds: 100_000_000)

    let snaps = await supervisor.healthSnapshots()
    let photosSnap = snaps.first { $0.kind == .photosArchive }
    let msgSnap = snaps.first { $0.kind == .messagesGmail }

    #expect(photosSnap?.state == .permissionDenied)
    #expect(msgSnap?.state == .running)

    // Verify Messages -> Gmail still processes a newly inserted message while Photos is denied!
    try rawDB.run("INSERT INTO handle(ROWID, id, service) VALUES (1, '+15550100999', 'iMessage')")
    try rawDB.run(
      """
      INSERT INTO chat(ROWID, chat_identifier, guid, display_name, service_name)
      VALUES (1, '+15550100999', 'iMessage;-;+15550100999', 'Alex', 'iMessage')
      """
    )
    try rawDB.run("INSERT INTO chat_handle_join(chat_id, handle_id) VALUES (1, 1)")
    try rawDB.run(
      """
      INSERT INTO message(ROWID, handle_id, text, guid, date, is_from_me, service)
      VALUES (1, 1, 'Hello during Photos denial', 'msg-live-1', ?, 0, 'iMessage')
      """,
      Int64((Date().timeIntervalSince1970 - MessageStore.appleEpochOffset) * 1_000_000_000)
    )
    try rawDB.run("INSERT INTO chat_message_join(chat_id, message_id) VALUES (1, 1)")

    let backfillSummary = try await relayService.runBackfill(since: Date(timeIntervalSince1970: 0))
    #expect(backfillSummary.relayedEmails >= 1)

    await supervisor.stopAll()
  }
}
