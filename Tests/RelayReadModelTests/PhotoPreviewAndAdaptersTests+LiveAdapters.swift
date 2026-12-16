import AdditionalSourcesCore
import Foundation
import IMsgCore
import IMsgRelayCore
import SQLite
import Testing

@testable import RelayReadModel

extension PhotoPreviewAndAdaptersTests {
  @Test("Live SQLite adapters for Messages, Notes, Voice Memos, Contacts, and --fixture-dir loader")
  func liveAdaptersAndFixtureDirLoader() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    // 1. SQLite MessagesStore fixture (temp SQLite file, never live ~/Library/Messages/chat.db)
    let chatDBPath = dir.appendingPathComponent("chat.sqlite").path
    let msgDB = try Connection(chatDBPath)
    try msgDB.execute(
      """
      CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT);
      CREATE TABLE chat (ROWID INTEGER PRIMARY KEY, chat_identifier TEXT, guid TEXT, display_name TEXT, service_name TEXT);
      CREATE TABLE chat_handle_join (chat_id INTEGER, handle_id INTEGER);
      CREATE TABLE message (
        ROWID INTEGER PRIMARY KEY, handle_id INTEGER, text TEXT, guid TEXT,
        associated_message_guid TEXT, associated_message_type INTEGER,
        date INTEGER, is_from_me INTEGER, service TEXT
      );
      CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER, message_date INTEGER);
      CREATE TABLE message_attachment_join (message_id INTEGER, attachment_id INTEGER);
      INSERT INTO handle VALUES (1, '+15550100101'), (2, '12345');
      INSERT INTO chat VALUES
        (1, '+15550100101', 'iMessage;-;+15550100101', 'Alice', 'iMessage'),
        (2, '12345', 'SMS;-;12345', '12345', 'SMS');
      INSERT INTO chat_handle_join VALUES (1, 1), (2, 2);
      INSERT INTO message VALUES
        (1, 1, 'Your login code is 654321', 'g-otp', NULL, 0, 750000010000000000, 0, 'iMessage'),
        (2, 1, 'See you at noon!', 'g-ok', NULL, 0, 750000005000000000, 0, 'iMessage'),
        (3, 2, 'Shortcode alert', 'g-sc', NULL, 0, 750000020000000000, 0, 'SMS');
      INSERT INTO chat_message_join VALUES
        (1, 1, 750000010000000000),
        (1, 2, 750000005000000000),
        (2, 3, 750000020000000000);
      """
    )

    let messagesAdapter = MessagesSourceAdapter(
      storeProvider: { try MessageStore(path: chatDBPath) },
      configProvider: { RelayConfig() }
    )
    let eligibleMsgs = try await messagesAdapter.listEligibleMessages(limitHint: 10)
    #expect(eligibleMsgs.count == 1)
    #expect(eligibleMsgs[0].rawRecordKey == "1:2")
    #expect(eligibleMsgs[0].snippet == "See you at noon!")

    // 2. SQLite NoteStore.sqlite fixture
    let notesDBPath = dir.appendingPathComponent("NoteStore.sqlite").path
    let notesDB = try Connection(notesDBPath)
    try notesDB.execute(
      """
      CREATE TABLE ZICCLOUDSYNCINGOBJECT (
        Z_PK INTEGER PRIMARY KEY, ZIDENTIFIER TEXT, ZTITLE1 TEXT, ZTITLE2 TEXT,
        ZSNIPPET TEXT, ZCREATIONDATE3 REAL, ZMODIFICATIONDATE1 REAL,
        ZFOLDER INTEGER, ZFOLDERTYPE INTEGER DEFAULT 0,
        ZISPASSWORDPROTECTED INTEGER DEFAULT 0, ZMARKEDFORDELETION INTEGER DEFAULT 0
      );
      CREATE TABLE ZICNOTEDATA (Z_PK INTEGER PRIMARY KEY, ZNOTE INTEGER, ZDATA BLOB);
      INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK, ZTITLE2) VALUES (1, 'Projects');
      INSERT INTO ZICCLOUDSYNCINGOBJECT(
        Z_PK, ZIDENTIFIER, ZTITLE1, ZSNIPPET, ZCREATIONDATE3, ZMODIFICATIONDATE1, ZFOLDER, ZMARKEDFORDELETION
      )
      VALUES (2, 'note-uuid-1', 'Design Spec', 'Overview', 750000000.0, 750000100.0, 1, 0);
      INSERT INTO ZICNOTEDATA(Z_PK, ZNOTE, ZDATA) VALUES (1, 2, X'46756C6C2074657874');
      """
    )
    let notesAdapter = NotesSourceAdapter(databasePath: notesDBPath)
    let noteList = try await notesAdapter.listNotes()
    #expect(noteList.count == 1)
    #expect(noteList[0].title == "Design Spec")

    // 3. Voice Memos SQLite metadata + transcript column (without audio bytes)
    let vmDir = dir.appendingPathComponent("VoiceMemos", isDirectory: true)
    try FileManager.default.createDirectory(at: vmDir, withIntermediateDirectories: true)
    // Write dummy non-audio placeholder so we prove audio bytes are never read or parsed.
    try Data().write(to: vmDir.appendingPathComponent("memo-1.m4a"))
    let vmDB = try Connection(vmDir.appendingPathComponent("CloudRecordings.db").path)
    try vmDB.execute(
      """
      CREATE TABLE ZCLOUDRECORDING (
        Z_PK INTEGER PRIMARY KEY, ZPATH TEXT, ZCUSTOMLABEL TEXT,
        ZDATE REAL, ZDURATION REAL, ZTRANSCRIPT TEXT, ZDELETIONDATE REAL
      );
      INSERT INTO ZCLOUDRECORDING VALUES (1, 'memo-1.m4a', 'Standup Notes', 750000000.0, 12.345, 'Ship M03 today.', NULL);
      """
    )
    let vmAdapter = VoiceMemosSourceAdapter(recordingsDirectory: vmDir)
    let memos = try await vmAdapter.listVoiceMemos()
    #expect(memos.count == 1)
    guard case .voiceMemo(let durationMs, let transcript) = memos[0].payload else {
      Issue.record("Expected voiceMemo payload")
      return
    }
    #expect(durationMs == 12_345)
    #expect(transcript == "Ship M03 today.")

    // 4. Contacts adapter
    let contactsAdapter = ContactsSourceAdapter(
      provider: InMemoryContactsSnapshotProvider(
        granted: true,
        records: [
          AppleContactRecord(
            identifier: "C-1",
            fullName: "Grace Hopper",
            phones: ["+15550100999"],
            emails: ["grace@example.com"]
          )
        ]
      )
    )
    let contactList = try await contactsAdapter.listContacts()
    #expect(contactList.count == 1)
    #expect(contactList[0].title == "Grace Hopper")

    // 5. --fixture-dir JSON loader
    let fixtureDir = dir.appendingPathComponent("fixtures", isDirectory: true)
    try FileManager.default.createDirectory(at: fixtureDir, withIntermediateDirectories: true)
    let notesJSON = """
      [{"noteID":"n-fx-1","title":"Fixture Note","folderName":"Inbox","snippet":"Hello",\
      "bodyText":"Hello world","createdAt":"2026-12-14T10:00:00Z","modifiedAt":"2026-12-14T11:00:00Z"}]
      """
    try Data(notesJSON.utf8).write(to: fixtureDir.appendingPathComponent("notes.json"))
    let loadedBackend = try FixtureDirectoryLoader.load(from: fixtureDir)
    let loadedNotes = try await loadedBackend.listNotes()
    #expect(loadedNotes.count == 1)
    #expect(loadedNotes[0].title == "Fixture Note")
  }
}
