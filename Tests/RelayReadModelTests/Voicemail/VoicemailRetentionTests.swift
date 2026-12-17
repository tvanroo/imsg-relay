#if os(macOS)
  import Foundation
  import Testing

  @testable import RelayReadModel

  struct VoicemailRetentionTests {
    @Test func unavailableModelPreservesEligibleTextAndRemovesDeletedOriginals() async throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      let worker = fixture.worker()
      try await worker.reconcile()
      #expect(try await worker.processOne())
      let item = try #require(try fixture.source.entry(id: fixture.id))
      #expect(fixture.texts.lookup(for: item).whisper != nil)
      let retention = try VoicemailRetention(
        source: fixture.source, directory: fixture.cache, key: fixture.key)
      fixture.texts.setAvailability(.unsupported)
      let fallback = fixture.texts.archiveLookup(for: item)
      #expect(fallback.whisper == nil && !fallback.pending && fallback.withholdAudio)
      let email = try #require(VoicemailArchiveContent(item, cached: fallback))
      #expect(!email.canReviewAudio)
      #expect(fixture.texts.text(for: item) == "Apple\nSynthetic Apple text")
      #expect(try await !retention.reconcile())
      fixture.texts.setAvailability(.automatic)
      #expect(fixture.texts.lookup(for: item).whisper == "Synthetic local words")
      fixture.texts.setAvailability(.unsupported)
      try ReaderFixture.database(fixture.source.database, "DELETE FROM ZSTOREDMESSAGE")
      #expect(try await !retention.reconcile())
      #expect(try await worker.progress().total == 0)
    }

    @Test func membershipScanDoesNotCreateJobsOrTreatPreparationAsUnsupported() async throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      let retention = try VoicemailRetention(
        source: fixture.source, directory: fixture.cache, key: fixture.key)
      #expect(try await !retention.reconcile())
      #expect(try await fixture.worker().progress().total == 0)
      let item = try #require(try fixture.source.entry(id: fixture.id))
      #expect(VoicemailArchiveContent(item, cached: fixture.texts.archiveLookup(for: item)) == nil)
      fixture.texts.setAvailability(.unsupported)
      let content = try #require(
        VoicemailArchiveContent(item, cached: fixture.texts.archiveLookup(for: item)))
      #expect(!content.canReviewAudio)
    }

    @Test func clearBlocksExistingResultsBeforeCleanupFinishes() async throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      let worker = fixture.worker()
      try await worker.reconcile()
      #expect(try await worker.processOne())
      let item = try #require(try fixture.source.entry(id: fixture.id))
      fixture.texts.setAvailability(.clearing)
      // A worker started before opt-out can still finish opening the cache.
      try fixture.reload()
      let blocked = fixture.texts.archiveLookup(for: item)
      #expect(blocked.whisper == nil && blocked.pending && blocked.withholdAudio)
      #expect(VoicemailArchiveContent(item, cached: blocked) == nil)
      try await worker.stop()
      fixture.texts.setAvailability(.automatic)
      #expect(fixture.texts.lookup(for: item).whisper == nil)
    }
  }
#endif
