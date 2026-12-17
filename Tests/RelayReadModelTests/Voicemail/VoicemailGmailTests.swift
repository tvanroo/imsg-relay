#if os(macOS)
  import CryptoKit
  import Foundation
  import IMsgRelayCore
  import Testing
  @testable import RelayReadModel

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
      label: String = "Voicemail", scenario: SyntheticMailbox.Scenario = .normal
    ) async throws -> VoicemailCopyProgress {
      try await archive.reconcile(
        consent: consent, clientID: "synthetic", labelName: label,
        transport: {
          SyntheticMailbox.Client(check: $0.beforeInsert, mailbox: mailbox, scenario: scenario)
        },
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

    @Test func customLabelPerAccountAndNoReplayAfterRename() async throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      let consent = VoicemailCopyConsent(since: .distantPast, reviewAudio: false)
      let mailbox = SyntheticMailbox()
      let first = try archive(fixture)
      let second = try archive(fixture, email: "other@example.test")
      await #expect(throws: (any Error).self) {
        _ = try await process(first, mailbox, consent, label: "INBOX")
      }
      _ = try await process(first, mailbox, consent, label: "Calls/Work")
      let restarted = try archive(fixture, create: false)
      _ = try await process(restarted, mailbox, consent, label: "Renamed")
      _ = try await process(second, mailbox, consent)
      #expect(await mailbox.requestedLabels == ["Calls/Work", "Voicemail"])
      #expect(await mailbox.copies.count == 2)
    }

    @Test func separateLabelsAndLegacyDefaults() throws {
      var config = try JSONDecoder().decode(
        RelayConfig.self, from: Data(#"{"rootLabel":"Texts"}"#.utf8))
      #expect(config.voicemailLabel == "Voicemail" && config.rootLabel == "Texts")
      config.setMessagesEnabled(true)
      for label in ["", " ", "line\r\nbreak", "Texts", "texts", "Spam", "[Gmail]/All Mail", "A//B"]
      {
        config.voicemailLabel = label
        #expect(config.voicemailLabelIssue != nil)
      }
      config.voicemailLabel = "Calls/Home"
      #expect(config.voicemailLabelIssue == nil)
      let roundTrip = try JSONDecoder().decode(RelayConfig.self, from: JSONEncoder().encode(config))
      #expect(roundTrip.voicemailLabel == "Calls/Home" && roundTrip.rootLabel == "Texts")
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

    @Test func audioPreferencePreservesHistoryButInvalidatesOldApprovals() async throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      let encoder = JSONEncoder()
      let decoder = JSONDecoder()
      let original = VoicemailCopyConsent(reviewAudio: true)
      let saved = try encoder.encode(original)
      #expect(!String(decoding: saved, as: UTF8.self).contains("historyAuthorization"))
      let legacy = try decoder.decode(VoicemailCopyConsent.self, from: saved)
      let mailbox = SyntheticMailbox()
      let first = try archive(fixture)
      let preview = try await first.preview(consent: legacy, allowed: { true })
      try await first.approve(preview, consent: legacy)
      let queued = try await process(first, mailbox, legacy)
      let review = try #require(queued.needsReview)
      await first.decide(review, approvedDigest: nil)
      let textOnly = legacy.reviewingAudio(false)
      let again = textOnly.reviewingAudio(true)
      #expect(again.since == legacy.since && again.revision != legacy.revision)
      #expect(again.reviewingAudio(true) == again)
      await #expect(throws: VoicemailGmailArchive.Failure.self) {
        try await first.approve(preview, consent: again)
      }
      let fresh = try await process(first, mailbox, again)
      #expect(fresh.needsReview != nil && fresh.needsReview != review)
      #expect(await mailbox.copies.isEmpty)

      let restored = try decoder.decode(
        VoicemailCopyConsent.self, from: encoder.encode(again.reviewingAudio(false)))
      let resumed = try archive(fixture, create: false)
      let remaining = try await resumed.preview(consent: restored, allowed: { true })
      #expect(remaining.count == 0)
      #expect(try await process(resumed, mailbox, restored).confirmed == 1)
      #expect(try await process(resumed, mailbox, restored).confirmed == 1)
      #expect(await mailbox.copies.count == 1)
      let mime = String(decoding: try #require(await mailbox.copies.first), as: UTF8.self)
      #expect(!mime.contains("Content-Disposition: attachment"))
    }

    @Test func freshConsentCannotInheritHistoryEvenIfQueueCleanupFailed() async throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      let first = try archive(fixture)
      let mailbox = SyntheticMailbox()
      let original = VoicemailCopyConsent(reviewAudio: true)
      let preview = try await first.preview(consent: original, allowed: { true })
      try await first.approve(preview, consent: original)
      let enabledAgain = VoicemailCopyConsent(since: original.since, reviewAudio: false)
      let resumed = try archive(fixture, create: false)
      #expect(try await process(resumed, mailbox, enabledAgain).confirmed == 0)
      #expect(await mailbox.copies.isEmpty)
      let pending = try await resumed.preview(consent: enabledAgain, allowed: { true })
      #expect(pending.count == 1)
      try await resumed.approve(pending, consent: enabledAgain)
      try await resumed.cancelHistory()
      #expect(try await process(resumed, mailbox, enabledAgain.reviewingAudio(true)).pending == 0)
      #expect(await mailbox.copies.isEmpty)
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
          transport: {
            SyntheticMailbox.Client(check: $0.beforeInsert, mailbox: client, scenario: .normal)
          },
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
  }

  extension VoicemailGmailTests {
    enum ReviewCase: CaseIterable, Sendable {
      case approved, replaced, withdrawn, withdrawnAtInsert
    }

    @Test(arguments: ReviewCase.allCases)
    func explicitAudioReviewAndStaleProcess(scenario: ReviewCase) async throws {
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
      if scenario == .withdrawn || scenario == .withdrawnAtInsert {
        let withdrawal: SyntheticMailbox.Scenario =
          scenario == .withdrawn
          ? .withdraw(first, review) : .withdrawAtInsert(first, review)
        await #expect(throws: VoicemailGmailArchive.Failure.self) {
          _ = try await process(first, client, consent, scenario: withdrawal)
        }
        #expect(await client.copies.isEmpty)
        #expect(try await process(first, client, consent).confirmed == 1)
        let message = try #require(await client.copies.first)
        #expect(!String(decoding: message, as: UTF8.self).contains("voicemail.m4a"))
        return
      }
      if scenario == .replaced {
        await #expect(throws: URLError.self) {
          _ = try await process(first, client, consent, scenario: .offline)
        }
        try Data("incomplete".utf8).write(to: #require(item.audioURL))
        try insertExcludedRows(fixture, from: 2, through: 2)
        try ReaderFixture.database(
          fixture.source.database, "UPDATE ZSTOREDMESSAGE SET ZDATEDELETED=NULL")
        let retry = try await process(first, client, consent)
        let changed = try #require(retry.needsReview)
        #expect(changed != review && retry.confirmed == 1 && retry.pending == 1)
        await first.decide(changed, approvedDigest: nil)
        #expect(try await process(first, client, consent).confirmed == 2)
        let copies = await client.copies
        #expect(
          copies.count == 2
            && copies.allSatisfy { !String(decoding: $0, as: UTF8.self).contains("voicemail.m4a") })
        return
      }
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

    @Test func neverCreateReplacementKeyForAnyExistingMailbox() throws {
      let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: directory) }
      #expect(try VoicemailGmailArchive.canCreateKey(in: directory))
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      #expect(try VoicemailGmailArchive.canCreateKey(in: directory))
      try Data([1]).write(to: directory.appendingPathComponent("unrelated.bin"))
      #expect(try !VoicemailGmailArchive.canCreateKey(in: directory))
    }

    @Test func destinationMigrationAndVoicemailOnlyAccount() throws {
      var account = GoogleDestination(isEnabled: true)
      account.config.userEmail = "one@example.test"
      account.config.gmailTransport = .imapAppPassword
      var saved = try #require(
        JSONSerialization.jsonObject(with: JSONEncoder().encode(account)) as? [String: Any])
      saved.removeValue(forKey: "hasVoicemail")
      var legacy = try #require(saved["config"] as? [String: Any])
      legacy.removeValue(forKey: "voicemailLabel")
      saved["config"] = legacy
      let old = try JSONDecoder().decode(
        GoogleDestination.self, from: JSONSerialization.data(withJSONObject: saved))
      #expect(!old.hasVoicemail && old.config.voicemailLabel == "Voicemail")
      account.hasVoicemail = true
      try GoogleDestinationsStore.validate([account], primaryEmail: "")
      #expect(account.usesIMAPForMessages && !account.requiresGoogleOAuth && !account.hasMessages)
      account.config.gmailTransport = .gmailAPI
      account.config.oauthClientID = "synthetic"
      try GoogleDestinationsStore.validate([account], primaryEmail: "")
      #expect(account.requiresGoogleOAuth && !account.usesIMAPForMessages && !account.hasMessages)
    }
  }

  extension VoicemailGmailTests {
    private func insertExcludedRows(_ fixture: VoicemailFixture, from first: Int, through last: Int)
      throws
    {
      try ReaderFixture.database(
        fixture.source.database,
        """
        WITH RECURSIVE newer(n) AS (
          VALUES(\(first)) UNION ALL SELECT n+1 FROM newer WHERE n < \(last)
        )
        INSERT INTO ZSTOREDMESSAGE
        SELECT n, CAST(printf('record%010d', n) AS BLOB), CAST(printf('call%012d', n) AS BLOB),
               ZDATECREATED+n, ZDURATION, ZMESSAGETYPE, ZMAILBOXTYPE, ZDATECREATED+n+60,
               ZISSENSITIVE, ZPROVIDER, ZFROM, ZFILETYPE, ZTRANSCRIPT
        FROM newer CROSS JOIN ZSTOREDMESSAGE WHERE Z_PK=1
        """)
    }

    @Test func waitingForAudioReviewDoesNotStarveNewlyReadyTranscripts() async throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      try insertExcludedRows(fixture, from: 2, through: 10001)
      try ReaderFixture.database(
        fixture.source.database,
        "UPDATE ZSTOREDMESSAGE SET ZDATEDELETED=NULL WHERE Z_PK=9976")
      let consent = VoicemailCopyConsent(since: .distantPast, reviewAudio: true)
      let client = SyntheticMailbox()
      let waiting = try archive(fixture, pending: true)
      let first = try await process(waiting, client, consent)
      #expect(first.isPartial && first.hasMore && first.pending == 1)
      let store = try archive(fixture, create: false)
      let next = try await process(store, client, consent)
      let review = try #require(next.needsReview)
      let ready = try await process(store, client, consent)
      #expect(ready.needsReview == review)
      #expect(ready.confirmed == 1)
      #expect(await client.copies.count == 1)
      await store.decide(review, approvedDigest: nil)
      let completed = try await process(store, client, consent)
      #expect(completed.confirmed == 2 && completed.needsReview == nil)
      #expect(await client.copies.count == 2)
    }

    @Test func newArrivalsPastOnePageAreDeliveredDuringOlderAudioReview() async throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      try insertExcludedRows(fixture, from: 2, through: 10001)
      let consent = VoicemailCopyConsent(since: .distantPast, reviewAudio: true)
      let client = SyntheticMailbox()
      let store = try archive(fixture)
      #expect(try await process(store, client, consent).hasMore)
      let next = try await process(store, client, consent)
      #expect(next.needsReview != nil)
      // One new transcript with no recording, followed by 25 deleted records.
      try insertExcludedRows(fixture, from: 10002, through: 10027)
      try ReaderFixture.database(
        fixture.source.database, "UPDATE ZSTOREDMESSAGE SET ZDATEDELETED=NULL WHERE Z_PK=10002")
      let newest = try await process(store, client, consent)
      #expect(newest.needsReview == next.needsReview)
      #expect(newest.confirmed == 1)
      #expect(await client.copies.count == 1)
    }

    @Test func historyContinuesPastTenThousandExcludedRowsAcrossRestart() async throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      try insertExcludedRows(fixture, from: 2, through: 10001)
      let consent = VoicemailCopyConsent(reviewAudio: false)
      let client = SyntheticMailbox()
      let store = try archive(fixture)
      let first = try await store.preview(consent: consent, allowed: { true })
      #expect(first.hasMore && first.count == 0 && first.estimatedBytes == 0)
      await #expect(throws: VoicemailGmailArchive.Failure.self) {
        _ = try await store.preview(
          consent: consent.reviewingAudio(true), after: first, allowed: { true })
      }
      let last = try await store.preview(consent: consent, after: first, allowed: { true })
      #expect(!last.hasMore && last.count == 1 && last.estimatedBytes > 0)
      try await store.approve(last, consent: consent)
      let partial = try await process(store, client, consent)
      #expect(partial.hasMore && partial.confirmed == 0)
      #expect(await client.copies.isEmpty)
      let resumed = try archive(fixture, create: false)
      let finished = try await process(resumed, client, consent)
      #expect(finished.isPartial && !finished.hasMore && finished.confirmed == 1)
      #expect(await client.copies.count == 1)
      let replay = try archive(fixture, create: false)
      _ = try await process(replay, client, consent)
      #expect(try await process(replay, client, consent).confirmed == 1)
      #expect(await client.copies.count == 1)
    }

    @Test func previewMeasuresReadyCopiesAndDefersWaitingJobs() async throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      let consent = VoicemailCopyConsent(reviewAudio: false)
      let mailbox = SyntheticMailbox()
      let busy = try archive(fixture, pending: true)
      let preview = try await busy.preview(consent: consent, allowed: { true })
      #expect(preview.count == 1 && preview.waiting == 1 && preview.estimatedBytes == 0)
      try await busy.approve(preview, consent: consent)
      #expect(try await process(busy, mailbox, consent).pending == 1)
      #expect(await mailbox.copies.isEmpty)
      let resumed = try archive(fixture, create: false)
      #expect(try await process(resumed, mailbox, consent).confirmed == 1)
      #expect(try await process(resumed, mailbox, consent).confirmed == 1)
      #expect(await mailbox.copies.count == 1)
    }

    @Test func previewUsesOnlySafeTranscriptsAndMatchesTheEncodedMessage() async throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      try ReaderFixture.database(
        fixture.source.database, "UPDATE ZSTOREDMESSAGE SET ZTRANSCRIPT=NULL")
      let consent = VoicemailCopyConsent(reviewAudio: false)
      let missing = try archive(fixture, whisper: nil)
      let empty = try await missing.preview(consent: consent, allowed: { true })
      #expect(empty.count == 1 && empty.waiting == 1 && empty.estimatedBytes == 0)
      let hidden = try archive(fixture, whisper: "verification code is 654321")
      let sensitive = try await hidden.preview(consent: consent, allowed: { true })
      #expect(sensitive.waiting == 1 && sensitive.estimatedBytes == 0)
      let ready = try archive(
        fixture, whisper: String(repeating: "Notes & plans <today> ", count: 500))
      let preview = try await ready.preview(consent: consent, allowed: { true })
      #expect(preview.waiting == 0 && preview.count == 1)
      let mailbox = SyntheticMailbox()
      try await ready.approve(preview, consent: consent)
      #expect(try await process(ready, mailbox, consent).confirmed == 1)
      let bytes = try #require(await mailbox.copies.first)
      #expect(preview.estimatedBytes == Int64(bytes.count))
    }
  }
#endif
