import Foundation
import IMsgCore
import SQLite
import Testing

@testable import IMsgRelayCore

@Suite("Google account source selection")
struct GoogleSourceRoutingTests {
  @Test("A duplicate chat outside the recent list blocks the allowlisted chat")
  func ambiguousAllowlist() async throws {
    let fixture = try MultiAccountIntegrationTests.Fixture()
    defer { fixture.cleanUp() }
    try fixture.writer.execute(
      "INSERT INTO chat VALUES (3, '  SeLeCteD  ', 'c3', 'Older', 'iMessage')")
    let gmail = SuspendedGmail()
    await gmail.resume()
    let config = RelayConfig(
      relaySMS: false, restrictToSelectedServices: true,
      filterMode: .allowlist, includedChatIdentifiers: ["selected"],
      enableContactEnrichmentSync: false)
    let warnings = AsyncStream.makeStream(of: String.self)
    let service = RelayService(
      messageStore: try MessageStore(
        path: fixture.directory.appendingPathComponent("chat.db").path),
      relayStore: try RelayStore(path: ":memory:"), gmailClient: gmail,
      peopleClient: MultiAccountIntegrationTests.NoContacts(),
      contactsDirectory: InMemoryContactsDirectory(cards: []), config: config
    ) { event in
      if event.level == .warning { warnings.continuation.yield(event.summary) }
    }
    let report = try await service.runBackfill(since: Date(timeIntervalSince1970: 1_700_000_000))
    warnings.continuation.finish()
    var results: [String] = []
    for await warning in warnings.stream { results.append(warning) }
    #expect(results == [RelaySourceError.ambiguousChat.localizedDescription])
    #expect(report.skippedMessages == 1)
    #expect(await !gmail.preparing)
    #expect(await gmail.imports == 0)
  }

  @Test("Enrichment skips shared phones and conflicting email matches", arguments: [true, false])
  func ambiguousGoogleContact(sharedPhone: Bool) async throws {
    let handle = "member@example.test"
    let card = ResolvedContactCard(
      fullName: "Household member", emails: [handle, "additional@example.test"],
      phones: ["+14155550123"], rawHandle: handle, normalizedHandle: handle)
    let first = GooglePersonRecord(
      resourceName: "people/first", etag: "1", displayName: "First",
      emails: [], phones: ["(415) 555-0123"])
    let second = GooglePersonRecord(
      resourceName: "people/second", etag: "2", displayName: "Second",
      emails: sharedPhone ? [] : ["  MEMBER@example.test "],
      phones: sharedPhone ? ["+14155550123"] : [])
    let engine = ContactSyncEngine(
      peopleClient: MultiAccountIntegrationTests.NoContacts(readOnlyFixture: [first, second]),
      contactsDirectory: InMemoryContactsDirectory(cards: [card]),
      store: try RelayStore(path: ":memory:"))
    let config = RelayConfig(
      relayIMessages: false, relaySMS: false, restrictToSelectedServices: true,
      enableContactEnrichmentSync: true)
    for dryRun in [true, false] {
      let report = try await engine.runSync(handles: [handle], config: config, dryRun: dryRun)
      #expect(report.actions == [.skip(handle: handle, reason: "ambiguous_google_contact")])
    }
  }

  @Test("An added account never cleans up an unrelated Google contact's aliases")
  func noAliasCleanup() async throws {
    let unrelated = GooglePersonRecord(
      resourceName: "people/synthetic", etag: "1", displayName: "Unrelated",
      emails: ["unrelated@example.test", "5550110@imessage.local"], phones: [])
    let engine = ContactSyncEngine(
      peopleClient: MultiAccountIntegrationTests.NoContacts(readOnlyFixture: [unrelated]),
      contactsDirectory: InMemoryContactsDirectory(cards: []),
      store: try RelayStore(path: ":memory:"))
    let config = RelayConfig(
      relayIMessages: false, relaySMS: false, restrictToSelectedServices: true,
      enableContactEnrichmentSync: true)
    let report = try await engine.runSync(handles: [], config: config, dryRun: false)
    #expect(report.actions.isEmpty)
  }

  private actor SuspendedGmail: GmailAPIClient {
    private(set) var preparing = false
    private(set) var imports = 0
    private var release = false

    func resume() { release = true }

    func ensureLabels(names: [String], clientID: String) async throws -> [String: String] {
      preparing = true
      // Simulate an API that completes even after task cancellation.
      while !release { await Task.yield() }
      return Dictionary(uniqueKeysWithValues: names.map { ($0, "id-\($0)") })
    }

    func importMessage(rawMime: Data, labelIDs: [String], threadID: String?, clientID: String)
      async throws -> GmailImportResult
    {
      imports += 1
      return GmailImportResult(messageID: "unexpected", threadID: "unexpected")
    }
  }

  @Test(
    "Stopping or withdrawing an account source cancels a queued import", arguments: [false, true])
  func recheckAfterSuspension(stop: Bool) async throws {
    let fixture = try MultiAccountIntegrationTests.Fixture()
    defer { fixture.cleanUp() }
    let gmail = SuspendedGmail()
    let ledger = try RelayStore(path: ":memory:")
    var config = RelayConfig(
      relaySMS: false, restrictToSelectedServices: true, enableContactEnrichmentSync: false)
    let service = RelayService(
      messageStore: try MessageStore(
        path: fixture.directory.appendingPathComponent("chat.db").path),
      relayStore: ledger, gmailClient: gmail,
      peopleClient: MultiAccountIntegrationTests.NoContacts(),
      contactsDirectory: InMemoryContactsDirectory(cards: []), config: config)
    let job = Task {
      try await service.runBackfill(since: Date(timeIntervalSince1970: 1_700_000_000))
    }
    let deadline = ContinuousClock.now + .seconds(5)
    while !(await gmail.preparing), ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    if stop {
      await service.stop()
    } else {
      config.relayIMessages = false
      await service.updateConfig(config)
    }
    await gmail.resume()
    #expect(await gmail.preparing)
    await #expect(throws: CancellationError.self) { _ = try await job.value }
    #expect(await gmail.imports == 0)
    #expect(try ledger.statsSnapshot().totalRelayedMessages == 0)
  }

  private func makeMessage(service: String, reaction: Bool = false) -> Message {
    Message(
      rowID: 4, chatID: 1, sender: "sender@example.test",
      text: reaction ? "Liked a private-reaction-quote" : "permitted-message",
      date: Date(timeIntervalSince1970: 1_800_000_000), isFromMe: false, service: service,
      handleID: 1, attachmentsCount: 1, guid: "test-synthetic",
      replyToText: "private-reply-quote", replyToSender: "private-sender", isReaction: reaction
    )
  }

  private func allowed(_ service: String, config: RelayConfig) -> Bool {
    RelayMessageFilter().evaluate(
      message: makeMessage(service: service), chatIdentifier: "one",
      participants: ["sender@example.test"], config: config
    ).isAllowed
  }

  @Test("One Messages switch follows a chat across services without widening older filters")
  func wholeConversation() throws {
    var config = GoogleDestination.defaultConfig
    config.includedChatIdentifiers = ["one"]
    config.relaySMS = true
    config.relayIMessages = true
    var previous = try #require(
      JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as? [String: Any])
    previous.removeValue(forKey: "includesAllTexts")
    config = try JSONDecoder().decode(
      RelayConfig.self, from: JSONSerialization.data(withJSONObject: previous))
    #expect(config.hasLimitedTextSelection)
    #expect(!allowed("RCS", config: config))
    config.setMessagesEnabled(true)
    config = try JSONDecoder().decode(RelayConfig.self, from: JSONEncoder().encode(config))
    #expect(!config.hasLimitedTextSelection)
    #expect(config.restrictToSelectedServices)
    for service in ["iMessage", "SMS", " Rcs ", "MMS", "", "FutureService"] {
      #expect(allowed(service, config: config))
      var restricted = config
      restricted.includedChatIdentifiers = ["different"]
      #expect(!allowed(service, config: restricted))
      restricted = config
      restricted.setMessagesEnabled(false)
      #expect(!allowed(service, config: restricted))
    }
  }

  @Test("Old configuration preserves existing service behavior")
  func legacy() throws {
    let old = try JSONDecoder().decode(RelayConfig.self, from: Data("{}".utf8))
    #expect(old.relayIMessages)
    #expect(old.relaySMS)
    #expect(!old.restrictToSelectedServices)
    #expect(allowed("RCS", config: old))
  }

  @Test("Only enabled message rows pass, independent of the chat's service")
  func perService() throws {
    for iMessage in [false, true] {
      for sms in [false, true] {
        let original = RelayConfig(
          relayIMessages: iMessage, relaySMS: sms, restrictToSelectedServices: true,
          enableContactEnrichmentSync: true
        )
        let data = try JSONEncoder().encode(original)
        var config = try JSONDecoder().decode(RelayConfig.self, from: data)
        #expect(config == original)
        #expect(allowed("iMessage", config: config) == iMessage)
        #expect(allowed(" sms ", config: config) == sms)
        #expect(!allowed("RCS", config: config))
        #expect(!allowed("", config: config))
        config.filterMode = .allowlist
        #expect(!allowed("iMessage", config: config))
        #expect(!allowed("SMS", config: config))
        config.includedChatIdentifiers = ["one"]
        #expect(allowed("SMS", config: config) == sms)
        #expect(allowed("iMessage", config: config) == iMessage)
        config.excludedKeywords = ["permitted-message"]
        #expect(!allowed("iMessage", config: config))
        #expect(!allowed("SMS", config: config))
      }
    }
    #expect(!allowed("unknown", config: RelayConfig(relaySMS: false)))
  }

  @Test("Scoped rollover and reaction messages omit unverified quotes and disabled filenames")
  func noImplicitQuotes() throws {
    let config = RelayConfig(
      userEmail: "receiver@example.test", restrictToSelectedServices: true, threadRolloverLimit: 10,
      relayImages: false, relayOtherAttachments: false
    )
    for reaction in [false, true] {
      let message = makeMessage(service: "SMS", reaction: reaction)
      let thread = ThreadStateRecord(
        chatIdentifier: "one", currentGmailThreadID: "t", lastRFCMessageID: "r",
        messageCount: 10, partNumber: 1, subjectBase: "Synthetic",
        firstMessageAt: message.date, updatedAt: message.date
      )
      let meta = AttachmentMeta(
        filename: "private-file.png", transferName: "private-file.png", uti: "public.png",
        mimeType: "image/png", totalBytes: 10, isSticker: false,
        originalPath: "/tmp/private-file.png", missing: true
      )
      let built = EmailBuilder().build(
        messages: [message],
        chat: ChatInfo(id: 1, identifier: "one", guid: "one", name: "Test", service: "iMessage"),
        participants: [], senderCard: nil, attachmentsByMessageID: [4: [meta]],
        existingThread: thread,
        rolloverRecap: [
          CachedRecapMessage(
            sentAt: message.date, senderLabel: "private-peer", bodyPreview: "private-body")
        ], config: config
      )
      #expect(built.isRollover)
      #expect(built.labelNames.contains("iMessage/SMS"))
      #expect(built.includedAttachmentCount == 0)
      #expect(built.omittedAttachmentNotes == ["[Attachment omitted]"])
      let mime = String(decoding: built.rawMimeData, as: UTF8.self)
      let parts = mime.components(separatedBy: "Content-Transfer-Encoding: base64\r\n\r\n")
        .dropFirst()
      #expect(parts.count == 2)
      for part in parts {
        let encoded = try #require(part.components(separatedBy: "\r\n--").first)
        let data = try #require(Data(base64Encoded: encoded, options: .ignoreUnknownCharacters))
        let body = String(decoding: data, as: UTF8.self)
        #expect(body.contains(reaction ? "Tapback" : "permitted-message"))
        #expect(!body.contains("private-"))
      }
    }
  }
}
