#if os(macOS)
  import Foundation
  import Testing

  @testable import RelayReadModel

  struct VoicemailEligibilityTests {
    @Test(arguments: ["0, NULL", "1, NULL", "0, 555555600"])
    func repeatedAudioIdentifierIsAmbiguousEvenWhenTwinIsExcluded(flags: String) async throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      let source = fixture.source
      let original = try #require(try source.entry(id: fixture.id))
      let worker = fixture.worker()
      try await worker.reconcile()
      #expect(try await worker.processOne())
      #expect(fixture.texts.lookup(for: original).whisper != nil)

      // Distinct calls can point to the same recording. The second row lives
      // outside the first page, and may already be sensitive or deleted.
      try ReaderFixture.database(
        source.database,
        """
        WITH RECURSIVE padding(n) AS (VALUES(2) UNION ALL SELECT n+1 FROM padding WHERE n<25)
        INSERT INTO ZSTOREDMESSAGE(Z_PK, ZMAILBOXTYPE) SELECT n,2 FROM padding;
        INSERT INTO ZSTOREDMESSAGE(
          Z_PK,ZRECORDUUID,ZCALLUUID,ZDATECREATED,ZDURATION,ZMESSAGETYPE,ZMAILBOXTYPE,
          ZISSENSITIVE,ZDATEDELETED,ZPROVIDER,ZFROM,ZFILETYPE,ZTRANSCRIPT)
        SELECT 26,ZRECORDUUID,X'AAAA1111222233334444555555555555',ZDATECREATED,ZDURATION,
          ZMESSAGETYPE,ZMAILBOXTYPE,\(flags),ZPROVIDER,ZFROM,ZFILETYPE,ZTRANSCRIPT
        FROM ZSTOREDMESSAGE WHERE Z_PK=1;
        """)
      let otherCall = "AAAA1111-2222-3333-4444-555555555555"
      #expect(try source.entry(id: fixture.id) == nil)
      #expect(try source.entry(callID: fixture.call) == nil)
      #expect(try source.entry(callID: otherCall) == nil)
      #expect(try source.identities(callIDs: [fixture.call, otherCall]).isEmpty)
      let first = try source.page(cursor: nil)
      #expect(first.items.isEmpty)
      let cursor = try #require(first.next)
      #expect(try source.page(cursor: cursor).items.isEmpty)
      #expect(try await worker.reconcile())
      #expect(try await worker.progress().completed == 1)
      #expect(try await !worker.reconcile())
      #expect(try await worker.progress().total == 0)
      #expect(fixture.texts.lookup(for: original).whisper == nil)

      try ReaderFixture.database(source.database, "DELETE FROM ZSTOREDMESSAGE WHERE Z_PK > 1")
      #expect(try source.identities(callIDs: [fixture.call]) == [fixture.call: fixture.id])
      #expect(try source.entry(callID: fixture.call)?.id == fixture.id)
      #expect(try await !worker.reconcile())
      #expect(try await worker.processOne())
    }

    @Test(arguments: [
      "ZISPRIVATE", "ZPROTECTIONSTATE", "ZISREDACTED", "ZVISIBILITY", "ZISHIDE", "ZSENSITIVEFLAG",
      "ZEXPIRATIONDATE", "ZSECURITYSTATE", "ZISCRYPTED",
    ])
    func unknownProtectionFieldsFailClosed(_ column: String) throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      try ReaderFixture.database(
        fixture.source.database,
        "ALTER TABLE ZSTOREDMESSAGE ADD COLUMN \(column) INTEGER DEFAULT 1")
      try checkUnsupported(fixture)
    }

    @Test func recordUniquenessRequiresAnIndexCoveringExcludedRows() throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      try ReaderFixture.database(
        fixture.source.database,
        """
        DROP INDEX messages;
        CREATE INDEX visibleOnly ON ZSTOREDMESSAGE(ZRECORDUUID) WHERE ZISSENSITIVE=0;
        """)
      try checkUnsupported(fixture)
    }

    private func checkUnsupported(_ fixture: VoicemailFixture) throws {
      let source = fixture.source
      #expect(throws: ReaderError.unsupported) { _ = try source.page(cursor: nil) }
      #expect(throws: ReaderError.unsupported) { _ = try source.entry(id: fixture.id) }
      #expect(throws: ReaderError.unsupported) { _ = try source.entry(callID: fixture.call) }
      #expect(throws: ReaderError.unsupported) {
        _ = try source.identities(callIDs: [fixture.call])
      }
    }
  }
#endif
