import Foundation
import IMsgCore
import Testing

@testable import IMsgRelayCore

@Suite("IMsgRelayCore Tests")
struct IMsgRelayCoreTests {

  // MARK: - Filter Tests

  @Test("Excludes 2FA/OTP codes and short-code senders")
  func excludesOTPAndShortCodes() {
    let filter = RelayMessageFilter()
    let config = RelayConfig(excludeOTPAndShortCodes: true)

    let otpMsg = Message(
      rowID: 1, chatID: 1, sender: "+18005551234",
      text: "Your verification code is 482910. Do not share this code.",
      date: Date(), isFromMe: false, service: "SMS", handleID: 1, attachmentsCount: 0, guid: "g1"
    )
    let otpDecision = filter.evaluate(
      message: otpMsg, chatIdentifier: "+18005551234", participants: ["+18005551234"], config: config)
    #expect(otpDecision == .skip(reason: "otp_code_detected"))

    let shortCodeMsg = Message(
      rowID: 2, chatID: 2, sender: "22395",
      text: "Your package was delivered.",
      date: Date(), isFromMe: false, service: "SMS", handleID: 2, attachmentsCount: 0, guid: "g2"
    )
    let shortDecision = filter.evaluate(
      message: shortCodeMsg, chatIdentifier: "22395", participants: ["22395"], config: config)
    #expect(shortDecision == .skip(reason: "short_code_sender"))

    let normalMsg = Message(
      rowID: 3, chatID: 3, sender: "+15551234567",
      text: "Meet me at 1234 Main St at 5pm?",
      date: Date(), isFromMe: false, service: "iMessage", handleID: 3, attachmentsCount: 0, guid: "g3"
    )
    let normalDecision = filter.evaluate(
      message: normalMsg, chatIdentifier: "+15551234567", participants: ["+15551234567"], config: config)
    #expect(normalDecision == .allow)
  }

  @Test("Denylist and Allowlist with keyword & regex filtering")
  func denylistAllowlistAndKeywords() {
    let filter = RelayMessageFilter()
    let denyConfig = RelayConfig(
      filterMode: .denylist,
      excludedHandles: ["(555) 111-2222"],
      excludedKeywords: ["secret-word", "/^spam\\d+$/"],
      excludeOTPAndShortCodes: false
    )

    let excludedSenderMsg = Message(
      rowID: 1, chatID: 1, sender: "+15551112222", text: "Hello",
      date: Date(), isFromMe: false, service: "iMessage", handleID: 1, attachmentsCount: 0, guid: "g1"
    )
    #expect(
      filter.evaluate(
        message: excludedSenderMsg, chatIdentifier: "+15551112222",
        participants: ["+15551112222"], config: denyConfig) == .skip(reason: "excluded_sender")
    )

    let regexMsg = Message(
      rowID: 2, chatID: 2, sender: "+15559998888", text: "SPAM42",
      date: Date(), isFromMe: false, service: "iMessage", handleID: 2, attachmentsCount: 0, guid: "g2"
    )
    #expect(
      filter.evaluate(
        message: regexMsg, chatIdentifier: "+15559998888",
        participants: ["+15559998888"], config: denyConfig) == .skip(reason: "excluded_regex:^spam\\d+$")
    )

    let allowConfig = RelayConfig(
      filterMode: .allowlist,
      includedHandles: ["+15557778888"],
      excludeOTPAndShortCodes: false
    )
    let notAllowed = Message(
      rowID: 3, chatID: 3, sender: "+15550001111", text: "Hey",
      date: Date(), isFromMe: false, service: "iMessage", handleID: 3, attachmentsCount: 0, guid: "g3"
    )
    #expect(
      filter.evaluate(
        message: notAllowed, chatIdentifier: "+15550001111",
        participants: ["+15550001111"], config: allowConfig) == .skip(reason: "not_in_allowlist")
    )
  }

  // MARK: - EmailBuilder & Rollover Tests

  @Test("Builds natural 1:1 incoming/outgoing emails and rolls over at threshold with recap")
  func emailBuilderNaturalExchangeAndRollover() throws {
    let builder = EmailBuilder()
    let config = RelayConfig(
      userEmail: "alex@workspace.example",
      rootLabel: "iMessage",
      threadRolloverLimit: 90,
      rolloverRecapMessageCount: 5,
      relayImages: false
    )

    let steve = ResolvedContactCard(
      fullName: "Steve Smith",
      givenName: "Steve",
      familyName: "Smith",
      emails: ["steve@company.com"],
      phones: ["+15551234567"],
      rawHandle: "+15551234567",
      normalizedHandle: "+15551234567"
    )
    let chat = ChatInfo(
      id: 10, identifier: "+15551234567", guid: "iMessage;-;+15551234567",
      name: "Steve Smith", service: "iMessage"
    )
    let incoming = Message(
      rowID: 100, chatID: 10, sender: "+15551234567", text: "Are we still on for Thursday?",
      date: Date(timeIntervalSince1970: 1_765_000_000), isFromMe: false,
      service: "iMessage", handleID: 1, attachmentsCount: 1, guid: "msg-guid-100"
    )
    let omittedImg = AttachmentMeta(
      filename: "~/Library/Messages/Attachments/photo.heic",
      transferName: "photo.heic", uti: "public.heic", mimeType: "image/heic",
      totalBytes: 120_000, isSticker: false, originalPath: "/tmp/nonexistent.heic", missing: false
    )

    let built1 = builder.build(
      messages: [incoming],
      chat: chat,
      participants: [steve],
      senderCard: steve,
      attachmentsByMessageID: [100: [omittedImg]],
      existingThread: nil,
      rolloverRecap: [],
      config: config
    )

    let mimeStr1 = String(decoding: built1.rawMimeData, as: UTF8.self)
    #expect(built1.subject == "iMessage: Steve Smith")
    #expect(built1.isRollover == false)
    #expect(built1.partNumber == 1)
    #expect(mimeStr1.contains("From: \"Steve Smith\" <steve@company.com>"))
    #expect(mimeStr1.contains("To: alex@workspace.example"))
    #expect(built1.omittedAttachmentNotes.count == 1)

    // Now test rollover when messageCount == 90
    let fullThread = ThreadStateRecord(
      chatIdentifier: chat.identifier,
      currentGmailThreadID: "gmail-thread-part1",
      lastRFCMessageID: "<imsg.prev@imessage.local>",
      messageCount: 90,
      partNumber: 1,
      subjectBase: "iMessage: Steve Smith",
      firstMessageAt: Date(timeIntervalSince1970: 1_760_000_000),
      updatedAt: Date(timeIntervalSince1970: 1_765_000_000)
    )
    let outgoing = Message(
      rowID: 101, chatID: 10, sender: "", text: "Yes, 2pm works great!",
      date: Date(timeIntervalSince1970: 1_765_000_120), isFromMe: true,
      service: "iMessage", handleID: nil, attachmentsCount: 0, guid: "msg-guid-101"
    )
    let recap = [
      CachedRecapMessage(
        sentAt: incoming.date, senderLabel: "Steve Smith",
        bodyPreview: "Are we still on for Thursday?")
    ]

    let builtRollover = builder.build(
      messages: [outgoing],
      chat: chat,
      participants: [steve],
      senderCard: nil,
      attachmentsByMessageID: [:],
      existingThread: fullThread,
      rolloverRecap: recap,
      config: config
    )

    let mimeStr2 = String(decoding: builtRollover.rawMimeData, as: UTF8.self)
    #expect(builtRollover.isRollover == true)
    #expect(builtRollover.partNumber == 2)
    #expect(builtRollover.gmailThreadID == nil)
    #expect(builtRollover.subject == "iMessage: Steve Smith (Part 2)")
    #expect(mimeStr2.contains("From: alex@workspace.example"))
    #expect(mimeStr2.contains("To: \"Steve Smith\" <steve@company.com>"))
    #expect(!mimeStr2.contains("In-Reply-To:"))
  }

  // MARK: - Contact Enrichment Sync Tests

  private actor MockPeopleClient: PeopleAPIClient {
    var connections: [GooglePersonRecord]
    var appendedCalls: [(String, [String], [String])] = []
    var createdCalls: [(String, [String], [String], String?)] = []
    var removedAliasCalls: [(String, [String])] = []

    init(connections: [GooglePersonRecord]) {
      self.connections = connections
    }

    func listConnections(clientID: String) async throws -> [GooglePersonRecord] {
      connections
    }

    func ensureContactGroup(name: String, clientID: String) async throws -> String {
      "contactGroups/imsg-relay-group"
    }

    func appendContactValues(
      person: GooglePersonRecord,
      newPhones: [String],
      newEmails: [String],
      clientID: String
    ) async throws -> GooglePersonRecord {
      appendedCalls.append((person.resourceName, newPhones, newEmails))
      return GooglePersonRecord(
        resourceName: person.resourceName,
        etag: "etag-updated",
        displayName: person.displayName,
        emails: person.emails + newEmails,
        phones: person.phones + newPhones
      )
    }

    func removeSyntheticAliases(
      person: GooglePersonRecord,
      aliasesToRemove: [String],
      clientID: String
    ) async throws -> GooglePersonRecord {
      removedAliasCalls.append((person.resourceName, aliasesToRemove))
      let removeSet = Set(aliasesToRemove.map { $0.lowercased() })
      return GooglePersonRecord(
        resourceName: person.resourceName,
        etag: "etag-cleaned",
        displayName: person.displayName,
        emails: person.emails.filter { !removeSet.contains($0.lowercased()) },
        phones: person.phones
      )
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
      createdCalls.append((fullName, phones, emails, groupResourceName))
      return GooglePersonRecord(
        resourceName: "people/new-\(fullName)",
        etag: "etag-new",
        displayName: fullName,
        emails: emails,
        phones: phones
      )
    }
  }

  @Test("Appends phone to existing Gmail contact matched by email without duplicating")
  func contactEnrichmentAppendsWithoutDuplicating() async throws {
    let steveApple = ResolvedContactCard(
      fullName: "Steve Smith",
      givenName: "Steve",
      familyName: "Smith",
      emails: ["steve@company.com"],
      phones: ["+15551234567"],
      rawHandle: "+15551234567",
      normalizedHandle: "+15551234567"
    )
    let aliceApple = ResolvedContactCard(
      fullName: "Alice Jones",
      givenName: "Alice",
      familyName: "Jones",
      emails: [],
      phones: ["+15559876543"],
      rawHandle: "+15559876543",
      normalizedHandle: "+15559876543"
    )

    let directory = InMemoryContactsDirectory(cards: [steveApple, aliceApple])
    let existingSteveInGoogle = GooglePersonRecord(
      resourceName: "people/steve-123",
      etag: "etag-1",
      displayName: "Steve Smith",
      emails: ["steve@company.com"],
      phones: []
    )
    let mockPeople = MockPeopleClient(connections: [existingSteveInGoogle])
    let store = try RelayStore(path: ":memory:")
    let engine = ContactSyncEngine(
      peopleClient: mockPeople,
      contactsDirectory: directory,
      store: store
    )
    let config = RelayConfig(oauthClientID: "test-client", contactGroupLabel: "iMessage Relay")

    // 1. Dry run first: should plan 1 append (Steve), 1 create (Alice), 1 skip (unnamed)
    let dryReport = try await engine.runSync(
      handles: ["+15551234567", "+15559876543", "+15550009999"],
      config: config,
      dryRun: true
    )
    #expect(dryReport.appendedCount == 1)
    #expect(dryReport.createdCount == 1)
    #expect(dryReport.skippedCount == 1)
    #expect(await mockPeople.appendedCalls.isEmpty)
    #expect(await mockPeople.createdCalls.isEmpty)

    // 2. Real run: appends Steve's phone to people/steve-123 and creates Alice in group
    let liveReport = try await engine.runSync(
      handles: ["+15551234567", "+15559876543", "+15550009999"],
      config: config,
      dryRun: false
    )
    #expect(liveReport.appendedCount == 1)
    #expect(liveReport.createdCount == 1)
    let appends = await mockPeople.appendedCalls
    #expect(appends.count == 1)
    #expect(appends[0].0 == "people/steve-123")
    #expect(appends[0].1 == ["+15551234567"])
    #expect(appends[0].2.isEmpty)

    let creates = await mockPeople.createdCalls
    #expect(creates.count == 1)
    #expect(creates[0].0 == "Alice Jones")
    #expect(creates[0].2 == ["15559876543@imessage.local"])
    #expect(creates[0].3 == "contactGroups/imsg-relay-group")

    // Verify backwards-compatible config decoding when new keys are omitted
    let minimalJSON = Data("{\"userEmail\":\"alex@workspace.example\"}".utf8)
    let decodedConfig = try JSONDecoder().decode(RelayConfig.self, from: minimalJSON)
    #expect(decodedConfig.userEmail == "alex@workspace.example")
    #expect(decodedConfig.bridgePhoneOnlyContactsWithAlias == true)

    // 3. Re-run: both Steve & Alice should be skipped as unchanged
    let secondRun = try await engine.runSync(
      handles: ["+15551234567", "+15559876543"],
      config: config,
      dryRun: false
    )
    #expect(secondRun.appendedCount == 0)
    #expect(secondRun.createdCount == 0)
    #expect(secondRun.skippedCount == 2)
  }

  // MARK: - SQLite State Store Tests

  @Test("RelayStore deduplicates GUIDs and persists thread state & checkpoints")
  func relayStorePersistence() throws {
    let store = try RelayStore(path: ":memory:")
    #expect(try store.isMessageRelayed(guid: "guid-1") == false)

    try store.recordRelayedMessages(
      guids: ["guid-1", "guid-2"],
      chatID: 42,
      maxRowID: 500,
      gmailMessageID: "gm-1",
      gmailThreadID: "gt-1"
    )
    #expect(try store.isMessageRelayed(guid: "guid-1") == true)
    #expect(try store.isMessageRelayed(guid: "guid-2") == true)

    try store.setLastProcessedRowID(500)
    #expect(try store.lastProcessedRowID() == 500)

    let state = ThreadStateRecord(
      chatIdentifier: "+15551234567",
      currentGmailThreadID: "gt-1",
      lastRFCMessageID: "<imsg.guid-2@imessage.local>",
      messageCount: 12,
      partNumber: 1,
      subjectBase: "iMessage: Steve",
      firstMessageAt: Date(timeIntervalSince1970: 1_760_000_000),
      updatedAt: Date(timeIntervalSince1970: 1_765_000_000)
    )
    try store.upsertThreadState(state)
    let loaded = try store.threadState(for: "+15551234567")
    #expect(loaded?.messageCount == 12)
    #expect(loaded?.currentGmailThreadID == "gt-1")
  }

  @Test("Maps local user's own phone handles to Me <userEmail> and never emits own @imessage.local")
  func mapsOwnPhoneHandleToMeIdentity() {
    let builder = EmailBuilder()
    let config = RelayConfig(
      userEmail: "alex@example.com",
      myDisplayName: "Alex Rivera",
      myHandles: ["+15550100100"]
    )
    let ownParticipant = ResolvedContactCard(
      fullName: "Alex Rivera",
      emails: [],
      phones: ["+15550100100"],
      rawHandle: "+15550100100",
      normalizedHandle: "+15550100100"
    )
    let jordan = ResolvedContactCard(
      fullName: "Jordan Lee",
      emails: ["jordan@example.org"],
      phones: ["+15550100200"],
      rawHandle: "+15550100200",
      normalizedHandle: "+15550100200"
    )
    let chat = ChatInfo(
      id: 99, identifier: "chat12345", guid: "iMessage;+;chat12345",
      name: "Family", service: "iMessage", lastAddressedHandle: "+15550100100"
    )
    // Simulate a message where sender is the user's own phone number even if isFromMe is false
    let msgFromOwnNumber = Message(
      rowID: 999, chatID: 99, sender: "+15550100100", text: "Checking in!",
      date: Date(), isFromMe: false, service: "iMessage", handleID: 5, attachmentsCount: 0, guid: "own-1"
    )

    let built = builder.build(
      messages: [msgFromOwnNumber],
      chat: chat,
      participants: [ownParticipant, jordan],
      senderCard: ownParticipant,
      attachmentsByMessageID: [:],
      existingThread: nil,
      rolloverRecap: [],
      config: config
    )
    let mime = String(decoding: built.rawMimeData, as: UTF8.self)
    #expect(mime.contains("From: \"Alex Rivera\" <alex@example.com>"))
    #expect(mime.contains("To: \"Jordan Lee\" <jordan@example.org>"))
    #expect(!mime.contains("15550100100@imessage.local"))
  }

  @Test("BackfillJobState resumes after clean interruptions and halts after repeated crashes")
  func backfillResumabilityAndCrashLoopGuard() throws {
    let store = try RelayStore(path: ":memory:")
    let since = Date(timeIntervalSince1970: 1_760_000_000)

    // 1. Clean interruption (sleep/reboot/update) -> shouldAutoResume == true
    let job1 = BackfillJobState(sinceDate: since, consecutiveUncleanStarts: 1, cleanlyInterrupted: false)
    try store.saveActiveBackfillJob(job1)
    try store.markActiveBackfillCleanlyInterrupted()
    let afterClean = try store.activeBackfillJob()
    #expect(afterClean?.cleanlyInterrupted == true)
    #expect(afterClean?.consecutiveUncleanStarts == 0)
    #expect(afterClean?.shouldAutoResume == true)

    // 2. Repeated unclean crashes without progress -> shouldAutoResume == false
    let crashedTwice = BackfillJobState(
      sinceDate: since, consecutiveUncleanStarts: 2, cleanlyInterrupted: false)
    try store.saveActiveBackfillJob(crashedTwice)
    let loadedCrash = try store.activeBackfillJob()
    #expect(loadedCrash?.shouldAutoResume == false)

    // 3. Clearing job removes it
    try store.clearActiveBackfillJob()
    #expect(try store.activeBackfillJob() == nil)
  }

  private final class MockAppleWriter: AppleContactsWriting, @unchecked Sendable {
    var records: [AppleContactRecord]
    var appended: [(String, [String], [String])] = []
    var created: [(String, [String], [String])] = []

    init(records: [AppleContactRecord]) {
      self.records = records
    }

    func listContacts(defaultRegion: String) throws -> [AppleContactRecord] {
      records
    }

    func appendValues(contactIdentifier: String, newPhones: [String], newEmails: [String]) throws {
      appended.append((contactIdentifier, newPhones, newEmails))
    }

    func createContact(
      givenName: String?, familyName: String?, fullName: String, phones: [String], emails: [String]
    ) throws {
      created.append((fullName, phones, emails))
    }
  }

  @Test("Two-way sync enriches Apple Contacts from Google Contacts and strips @imessage.local")
  func twoWaySyncEnrichesAppleContactsSafely() async throws {
    let existingAppleSam = AppleContactRecord(
      identifier: "apple-sam-1",
      fullName: "Sam Taylor",
      phones: ["+15550100300"],
      emails: []
    )
    let googleSam = GooglePersonRecord(
      resourceName: "people/sam-1",
      etag: "etag-sam",
      displayName: "Sam Taylor",
      emails: ["sam@example.com", "15550100300@imessage.local"],
      phones: ["+15550100300"]
    )
    let googleMorgan = GooglePersonRecord(
      resourceName: "people/morgan-1",
      etag: "etag-morgan",
      displayName: "Morgan Lee",
      emails: ["morgan@example.com"],
      phones: ["+15550100400"]
    )

    let mockPeople = MockPeopleClient(connections: [googleSam, googleMorgan])
    let mockApple = MockAppleWriter(records: [existingAppleSam])
    let directory = InMemoryContactsDirectory(cards: [])
    let store = try RelayStore(path: ":memory:")
    let engine = ContactSyncEngine(
      peopleClient: mockPeople,
      contactsDirectory: directory,
      appleWriter: mockApple,
      store: store
    )
    let config = RelayConfig(
      oauthClientID: "test-client",
      enableTwoWayContactSync: true
    )

    // Dry run: plans 1 Apple append + 1 Apple create without mutating Apple Contacts
    let dry = try await engine.runSync(handles: [], config: config, dryRun: true)
    #expect(dry.appendedCount == 1)
    #expect(dry.createdCount == 1)
    #expect(mockApple.appended.isEmpty)
    #expect(mockApple.created.isEmpty)

    // Live run: appends sam@example.com (NOT @imessage.local) to Sam and creates Morgan
    let live = try await engine.runSync(handles: [], config: config, dryRun: false)
    #expect(live.appendedCount == 1)
    #expect(live.createdCount == 1)
    #expect(mockApple.appended.count == 1)
    #expect(mockApple.appended[0].0 == "apple-sam-1")
    #expect(mockApple.appended[0].2 == ["sam@example.com"])
    #expect(mockApple.created.count == 1)
    #expect(mockApple.created[0].0 == "Morgan Lee")

    // Phase 3 cleanup: Sam now has a real email AND an @imessage.local alias -> alias removed!
    let cleanups = await mockPeople.removedAliasCalls
    #expect(cleanups.count == 1)
    #expect(cleanups[0].0 == "people/sam-1")
    #expect(cleanups[0].1 == ["15550100300@imessage.local"])
  }

  @Test("Tapback reactions are enabled by default and formatted with emoji for AI context")
  func tapbackDefaultAndFormatting() {
    let config = RelayConfig(userEmail: "alex@example.com")
    #expect(config.relayTapbacks == true)

    let filter = RelayMessageFilter()
    let tapback = Message(
      rowID: 500, chatID: 10, sender: "+15550100200",
      text: "Liked \"Does 4pm work?\"",
      date: Date(), isFromMe: false, service: "iMessage", handleID: 1, attachmentsCount: 0,
      guid: "tb-1",
      reaction: Message.ReactionMetadata(
        isReaction: true, reactionType: .like, isReactionAdd: true, reactedToGUID: "orig-1"
      )
    )
    let decision = filter.evaluate(
      message: tapback, chatIdentifier: "+15550100200", participants: ["+15550100200"], config: config)
    #expect(decision == .allow)

    let builder = EmailBuilder()
    let jordan = ResolvedContactCard(
      fullName: "Jordan Lee", emails: ["jordan@example.org"], phones: ["+15550100200"],
      rawHandle: "+15550100200", normalizedHandle: "+15550100200"
    )
    let chat = ChatInfo(
      id: 10, identifier: "+15550100200", guid: "iMessage;-;+15550100200",
      name: "Jordan Lee", service: "iMessage"
    )
    let built = builder.build(
      messages: [tapback], chat: chat, participants: [jordan], senderCard: jordan,
      attachmentsByMessageID: [:], existingThread: nil, rolloverRecap: [], config: config
    )
    #expect(built.recapEntries.first?.bodyPreview.contains("👍 [Tapback: like]") == true)
  }
}
