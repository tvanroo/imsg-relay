#if os(macOS)
  import Foundation
  import Testing
  @testable import RelayReadModel

  @Suite("Voicemail cache recovery")
  struct VoicemailCacheRecoveryTests {
    private func addNewer(_ fixture: VoicemailFixture) throws -> LocalVoicemail {
      let id = "12345678-1234-1234-1234-123456789ABD"
      try Data("second synthetic recording".utf8).write(
        to: fixture.root.appendingPathComponent("Assets/12/\(id).m4a"))
      try ReaderFixture.database(
        fixture.source.database,
        """
        INSERT INTO ZSTOREDMESSAGE
        SELECT 2, X'12345678123412341234123456789ABD', X'11111111222233334444555555555556',
          ZDATECREATED+200, ZDURATION, ZMESSAGETYPE, ZMAILBOXTYPE, ZDATEDELETED, ZISSENSITIVE,
          ZPROVIDER, ZFROM, ZFILETYPE, ZTRANSCRIPT
        FROM ZSTOREDMESSAGE WHERE Z_PK=1;
        """)
      return try #require(try fixture.source.entry(id: id))
    }

    @Test func corruptQueueHeadDoesNotBlockHealthyJobsOrRepairOnRead() async throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      let newer = try addNewer(fixture)
      let older = try #require(try fixture.source.entry(id: fixture.id))
      let worker = fixture.worker()
      try await worker.reconcile()
      try fixture.texts.withCache { store in
        try store.sql("UPDATE jobs SET payload=X'01' WHERE id=?", [store.reference(newer.id)])
      }

      #expect(try await worker.processOne())
      #expect(fixture.texts.lookup(for: older).whisper == "Synthetic local words")
      #expect(try await !worker.processOne())
      #expect(fixture.texts.archiveLookup(for: newer).pending)
      #expect(try await worker.progress().total == 2)
      try fixture.reload()
      try await worker.reconcile()
      #expect(try await worker.progress().completed == 1)
      #expect(try await worker.processOne())
      #expect(fixture.texts.lookup(for: newer).whisper == "Synthetic local words")
      #expect(try await !worker.processOne())
    }

    @Test func swappedCompletedPayloadFallsBackAndOnlyDamagedRowIsRequeued() async throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      let newer = try addNewer(fixture)
      let older = try #require(try fixture.source.entry(id: fixture.id))
      let oldID = fixture.id
      let worker = fixture.worker { item in item.id == oldID ? "First text" : "Second text" }
      try await worker.reconcile()
      #expect(try await worker.processOne())
      #expect(try await worker.processOne())
      try fixture.texts.withCache { store in
        try store.sql(
          "UPDATE jobs SET payload=(SELECT payload FROM jobs WHERE id=?) WHERE id=?",
          [store.reference(older.id), store.reference(newer.id)])
      }
      let before = fixture.texts.archiveLookup(for: newer)
      #expect(before.pending && before.withholdAudio && before.whisper == nil)
      #expect(fixture.texts.text(for: newer)?.contains("Apple\nSynthetic Apple text") == true)
      #expect(try await worker.progress().completed == 2)
      try await worker.reconcile()
      #expect(try await worker.progress().completed == 1)
      #expect(fixture.texts.lookup(for: older).whisper == "First text")
      #expect(try await worker.processOne())
      #expect(fixture.texts.lookup(for: newer).whisper == "Second text")
      #expect(try await !worker.processOne())
    }

    @Test func oversizedEncodedTranscriptUsesBoundedRetriesAcrossScans() async throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      let escaped = String(repeating: "\"", count: 262143) + "a"
      #expect(VoicemailTranscripts.redact(escaped)?.utf8.count == 262144)
      let worker = fixture.worker { _ in escaped }
      var now = Date()
      try await worker.reconcile()
      for _ in 1...6 {
        #expect(try await worker.processOne(now: now))
        try await worker.reconcile()
        #expect(try await !worker.processOne(now: now))
        now.addTimeInterval(3600)
      }
      try fixture.reload()
      try await worker.reconcile()
      let progress = try await worker.progress(now: now)
      #expect(progress.failed == 1)
      #expect(progress.completed == 0)
      #expect(!progress.hasDueWork)
    }

    @Test func repairingCompletedJobPreservesOtherJobsRetryDeadline() async throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      let newer = try addNewer(fixture)
      let oldID = fixture.id
      let worker = fixture.worker { item in
        if item.id == oldID { throw ReaderError.busy }
        return "Synthetic local words"
      }
      let now = Date()
      try await worker.reconcile()
      #expect(try await worker.processOne(now: now))
      #expect(try await worker.processOne(now: now))
      try fixture.texts.withCache { store in
        try store.sql("UPDATE jobs SET payload=X'01' WHERE id=?", [store.reference(newer.id)])
      }
      try await worker.reconcile()
      #expect(try await worker.processOne(now: now))
      #expect(fixture.texts.lookup(for: newer).whisper != nil)
      #expect(try await !worker.processOne(now: now.addingTimeInterval(58)))
      #expect(try await worker.processOne(now: now.addingTimeInterval(61)))
    }

    @Test func failedTransactionNeverReplacesAValidJobOrConfirmsRepair() async throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      let newer = try addNewer(fixture)
      let older = try #require(try fixture.source.entry(id: fixture.id))
      let worker = fixture.worker()
      try await worker.reconcile()
      #expect(try await worker.processOne())
      #expect(try await worker.processOne())
      try fixture.texts.withCache { store in
        try store.sql("UPDATE jobs SET payload=X'01' WHERE id=?", [store.reference(newer.id)])
        try store.sql(
          """
          CREATE TEMP TRIGGER block_refresh BEFORE UPDATE OF generation ON jobs
          BEGIN SELECT RAISE(ABORT, 'Synthetic write failure'); END
          """)
      }
      await #expect(throws: ReaderError.unavailable) { _ = try await worker.reconcile() }
      #expect(try await worker.progress().completed == 2)
      #expect(fixture.texts.lookup(for: older).whisper != nil)
      #expect(fixture.texts.lookup(for: newer).pending)
      try fixture.texts.withCache { try $0.sql("DROP TRIGGER block_refresh") }
      try await worker.reconcile()
      #expect(try await worker.progress().completed == 1)
      #expect(try await worker.processOne())
      #expect(try await worker.progress().completed == 2)
    }
  }
#endif
