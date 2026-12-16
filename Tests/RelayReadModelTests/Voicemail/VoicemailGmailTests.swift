#if os(macOS)
  import CryptoKit
  import Foundation
  import IMsgRelayCore
  import Testing
  @testable import RelayReadModel

  private actor SyntheticMailbox {
    enum Scenario: Sendable {
      case normal, offline, uncertain
      case delete(URL)
    }
    var copies = [Data]()
    func record(_ data: Data) { copies.append(data) }

    struct Client: GmailAPIClient {
      let check: VoicemailGmailArchive.Authorize
      let mailbox: SyntheticMailbox
      let scenario: Scenario
      func ensureLabels(names: [String], clientID: String) async throws -> [String: String] {
        #expect(names == ["Voicemail"])
        if case .offline = scenario { throw URLError(.notConnectedToInternet) }
        if case .delete(let db) = scenario {
          try ReaderFixture.database(db, "UPDATE ZSTOREDMESSAGE SET ZDATEDELETED=123")
        }
        return ["Voicemail": "label"]
      }

      func importMessage(rawMime: Data, labelIDs: [String], threadID: String?, clientID: String)
        async throws -> GmailImportResult
      {
        #expect(labelIDs == ["label"])
        #expect(threadID == nil)
        try await check()
        await mailbox.record(rawMime)
        if case .uncertain = scenario { throw URLError(.timedOut) }
        return GmailImportResult(messageID: "copy", threadID: "thread")
      }
    }
  }

  @Suite("Voicemail Gmail copies")
  struct VoicemailGmailTests {
    private func archive(
      _ fixture: VoicemailFixture, email: String = "one@example.test",
      create: Bool = true, whisper: String? = "Local words", pending: Bool = false
    )
      throws -> VoicemailGmailArchive
    {
      try VoicemailGmailArchive(
        email: email, source: fixture.source, key: fixture.key,
        directory: fixture.root.appendingPathComponent("Copies"), creating: create,
        lookup: { _ in (whisper, pending, false) })
    }

    private func process(
      _ archive: VoicemailGmailArchive, _ mailbox: SyntheticMailbox,
      _ consent: VoicemailCopyConsent,
      scenario: SyntheticMailbox.Scenario = .normal
    ) async throws -> VoicemailCopyProgress {
      try await archive.reconcile(
        consent: consent, clientID: "synthetic",
        transport: { SyntheticMailbox.Client(check: $0, mailbox: mailbox, scenario: scenario) },
        allowed: { true })
    }

    private func body(_ raw: Data) throws -> String {
      let mime = String(decoding: raw, as: UTF8.self)
      #expect(!mime.contains("\r\nTo:"))
      #expect(!mime.contains("15550101111"))
      #expect(!mime.contains("12345678-1234-1234-1234-123456789ABC"))
      let pieces = mime.components(separatedBy: "Content-Transfer-Encoding: base64\r\n\r\n")
      let text = try #require(pieces.dropFirst().first?.components(separatedBy: "\r\n--").first)
      return String(
        decoding: try #require(Data(base64Encoded: text, options: .ignoreUnknownCharacters)),
        as: UTF8.self)
    }

    @Test func newOnlyBackfillAndMailboxIsolation() async throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      let consent = VoicemailCopyConsent(reviewAudio: false)
      let client = SyntheticMailbox()
      let first = try archive(fixture)
      let second = try archive(fixture, email: "two@example.test")
      #expect(try await process(first, client, consent).confirmed == 0)
      let preview = try await first.preview(consent: consent, allowed: { true })
      #expect(preview.count == 1 && preview.estimatedBytes > 0)
      await #expect(throws: (any Error).self) {
        try await second.approve(preview, consent: consent)
      }
      try await first.approve(preview, consent: consent)
      try await first.approve(preview, consent: consent)
      let resumed = try archive(fixture, create: false)
      #expect(try await process(resumed, client, consent).confirmed == 1)
      #expect(try await process(resumed, client, consent).confirmed == 1)
      #expect(try await process(second, client, consent).confirmed == 0)
      #expect(await client.copies.count == 1)
      let content = try body(#require(await client.copies.first))
      #expect(
        content.contains(
          "Whisper transcript\nLocal words\n\nApple transcript\nSynthetic Apple text"))
      #expect(content.contains("12 seconds · •••1111"))
      try ReaderFixture.database(fixture.source.database, "DELETE FROM ZSTOREDMESSAGE")
      #expect(try await process(resumed, client, consent).confirmed == 1)
      #expect(await client.copies.count == 1)
    }

    @Test func ambiguousNeverReplaysAndDefinitePreflightFailureRetries() async throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      let consent = VoicemailCopyConsent(since: .distantPast, reviewAudio: false)
      let client = SyntheticMailbox()
      let first = try archive(fixture)
      await #expect(throws: URLError.self) {
        _ = try await process(first, client, consent, scenario: .offline)
      }
      let state = try await process(first, client, consent, scenario: .uncertain)
      #expect(state.confirmed == 0 && state.uncertainReference != nil)
      let restarted = try archive(fixture, create: false)
      #expect(
        try await process(restarted, client, consent).uncertainReference == state.uncertainReference
      )
      #expect(await client.copies.count == 1)
      try await restarted.markReviewed(
        reference: #require(state.uncertainReference), confirmedMissing: false)
      #expect(try await process(restarted, client, consent).uncertainReference == nil)
      #expect(await client.copies.count == 1)
    }

    @Test func sourceDeletionAndAccessLossCancelBeforeInsert() async throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      let consent = VoicemailCopyConsent(since: .distantPast, reviewAudio: false)
      let client = SyntheticMailbox()
      let first = try archive(fixture)
      await #expect(throws: (any Error).self) {
        _ = try await first.reconcile(
          consent: consent, clientID: "test",
          transport: { SyntheticMailbox.Client(check: $0, mailbox: client, scenario: .normal) },
          allowed: { false })
      }
      await #expect(throws: (any Error).self) {
        _ = try await process(first, client, consent, scenario: .delete(fixture.source.database))
      }
      #expect(await client.copies.isEmpty)
      #expect(try await process(first, client, consent).uncertainReference == nil)
    }

    @Test func transcriptStatesAndSensitiveSpeech() async throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      let consent = VoicemailCopyConsent(since: .distantPast, reviewAudio: true)
      let client = SyntheticMailbox()
      let pending = try archive(fixture, pending: true)
      #expect(try await process(pending, client, consent).pending == 1)
      let apple = try archive(fixture, whisper: "Your verification code is 654321")
      #expect(try await process(apple, client, consent).withheld == 1)
      let text = try body(#require(await client.copies.first))
      #expect(text.contains("Whisper transcript\nUnavailable"))
      #expect(text.contains("Apple transcript\nSynthetic Apple text"))
      #expect(!text.contains("654321"))
      try ReaderFixture.database(
        fixture.source.database, "UPDATE ZSTOREDMESSAGE SET ZTRANSCRIPT=NULL")
      let neither = try archive(fixture, email: "two@example.test", whisper: nil)
      #expect(try await process(neither, client, consent).pending == 1)
      let local = try archive(fixture, email: "two@example.test")
      let waiting = try await process(local, client, consent)
      let review = try #require(waiting.needsReview)
      await #expect(throws: (any Error).self) { _ = try await local.playback(review) }
      #expect(await client.copies.count == 1)
      await local.decide(review, approvedDigest: nil)
      #expect(try await process(local, client, consent).withheld == 1)
      let textOnly = try body(#require(await client.copies.last))
      #expect(textOnly.contains("Apple transcript\nUnavailable"))
      #expect(textOnly.contains("Whisper transcript\nLocal words"))
    }

    @Test func explicitAudioReviewAndStaleProcess() async throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      let item = try #require(try fixture.source.entry(id: fixture.id))
      try VoicemailTests.writeSyntheticAudio(#require(item.audioURL))
      let consent = VoicemailCopyConsent(since: .distantPast, reviewAudio: true)
      let client = SyntheticMailbox()
      let first = try archive(fixture)
      let stale = try archive(fixture, create: false)
      let review = try #require(try await process(first, client, consent).needsReview)
      let bytes = try await first.playback(review)
      #expect(await client.copies.isEmpty)
      await first.decide(review, approvedDigest: Data(SHA256.hash(data: bytes)))
      #expect(try await process(first, client, consent).confirmed == 1)
      let mime = String(decoding: try #require(await client.copies.first), as: UTF8.self)
      #expect(mime.contains("voicemail.m4a"))
      let attachment = try #require(
        mime.components(separatedBy: "base64\r\n\r\n").last?.components(separatedBy: "\r\n--").first
      )
      #expect(Data(base64Encoded: attachment, options: .ignoreUnknownCharacters) == bytes)
      await stale.decide(review, approvedDigest: Data(SHA256.hash(data: bytes)))
      await #expect(throws: (any Error).self) { _ = try await process(stale, client, consent) }
      #expect(await client.copies.count == 1)
    }

    @Test func attachmentTypeAndSizeLimits() throws {
      func build(_ ext: String, _ size: Int) throws -> Data {
        try EmailBuilder.voicemail(
          reference: String(repeating: "a", count: 64), date: Date(), duration: 12,
          maskedCaller: nil,
          whisper: "hello", apple: nil, audio: Data(repeating: 1, count: size), fileExtension: ext)
      }
      #expect(throws: GmailClientError.self) { _ = try build("mp4", 50) }
      #expect(throws: GmailClientError.self) { _ = try build("amr", 10_000_001) }
      let mime = String(decoding: try build("m4a", 500), as: UTF8.self)
      #expect(mime.contains("Content-Disposition: attachment; filename=\"voicemail.m4a\""))
    }

    @Test func destinationMigrationAndVoicemailOnlyAccount() throws {
      var account = GoogleDestination(isEnabled: true)
      account.config.userEmail = "one@example.test"
      account.config.gmailTransport = .imapAppPassword
      var saved = try #require(
        JSONSerialization.jsonObject(with: JSONEncoder().encode(account)) as? [String: Any])
      saved.removeValue(forKey: "hasVoicemail")
      let old = try JSONDecoder().decode(
        GoogleDestination.self, from: JSONSerialization.data(withJSONObject: saved))
      #expect(!old.hasVoicemail)
      account.hasVoicemail = true
      try GoogleDestinationsStore.validate([account], primaryEmail: "")
      #expect(account.usesIMAPForMessages && !account.requiresGoogleOAuth && !account.hasMessages)
      account.config.gmailTransport = .gmailAPI
      account.config.oauthClientID = "synthetic"
      try GoogleDestinationsStore.validate([account], primaryEmail: "")
      #expect(account.requiresGoogleOAuth && !account.usesIMAPForMessages && !account.hasMessages)
    }
  }
#endif
