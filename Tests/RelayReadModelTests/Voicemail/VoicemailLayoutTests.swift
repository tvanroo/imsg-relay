#if os(macOS)
  import Foundation
  import Testing
  @testable import RelayReadModel

  struct VoicemailLayoutTests {
    private func setup(_ fixture: VoicemailFixture) throws {
      try ReaderFixture.database(
        fixture.source.database,
        """
        DROP INDEX messages;
        DROP INDEX calls;
        ALTER TABLE ZSTOREDMESSAGE RENAME TO synthetic;
        CREATE TABLE ZSTOREDMESSAGE (
          Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER, ZISRTT INTEGER, ZISREAD INTEGER,
          ZISSENSITIVE INTEGER, ZMAILBOXTYPE INTEGER, ZMAILBOXTYPEV2 INTEGER, ZMESSAGETYPE INTEGER,
          ZTRANSCRIPTIONSTATUS INTEGER, ZDATECREATED TIMESTAMP, ZDATEDELETED TIMESTAMP, ZDATEMODIFIED TIMESTAMP,
          ZDURATION FLOAT, ZFILETYPE VARCHAR, ZFROM VARCHAR, ZPROVIDER VARCHAR, ZQUALITY VARCHAR,
          ZRECIPIENT VARCHAR, ZSIMID VARCHAR, ZTHUMBNAILTYPE VARCHAR, ZTRANSCRIPTTYPE VARCHAR,
          ZCALLUUID BLOB, ZCONVERSATIONID BLOB, ZRECORDUUID BLOB, ZREMINDERUUID BLOB, ZMESSAGEFILE BLOB,
          ZMESSAGETHUMBNAIL BLOB, ZSENSITIVITYANALYSISDATA BLOB, ZSPAMVERDICTDATA BLOB,
          ZSUMMARYDATA BLOB, ZTRANSCRIPT BLOB, ZTRANSCRIPTDATA BLOB);
        INSERT INTO ZSTOREDMESSAGE(
          Z_PK,ZRECORDUUID,ZCALLUUID,ZDATECREATED,ZDURATION,ZMESSAGETYPE,ZMAILBOXTYPE,ZDATEDELETED,
          ZISSENSITIVE,ZPROVIDER,ZFROM,ZFILETYPE,ZTRANSCRIPT,ZMAILBOXTYPEV2)
        SELECT *, -1 FROM synthetic;
        """)
    }

    @Test func exactUnindexedLayout() throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      try setup(fixture)
      let source = fixture.source
      #expect(try source.entry(id: fixture.id)?.id == fixture.id)
      #expect(try source.entry(callID: fixture.call)?.appleText == "Synthetic Apple text")
      #expect(try source.identities(callIDs: [fixture.call]) == [fixture.call: fixture.id])
      #expect(try source.page(cursor: nil).items.map(\.id) == [fixture.id])
      try ReaderFixture.database(
        source.database,
        """
        INSERT INTO ZSTOREDMESSAGE(Z_PK,ZRECORDUUID,ZISSENSITIVE)
          SELECT 2,ZRECORDUUID,1 FROM ZSTOREDMESSAGE WHERE Z_PK=1;
        """)
      #expect(try source.entry(callID: fixture.call) == nil)
      #expect(try source.identities(callIDs: [fixture.call]).isEmpty)
      #expect(try source.page(cursor: nil).items.isEmpty)
      try ReaderFixture.database(
        source.database, "ALTER TABLE ZSTOREDMESSAGE ADD COLUMN NEWFIELD TEXT;")
      #expect(throws: ReaderError.unsupported) { try source.page(cursor: nil) }
    }

    @Test(arguments: [
      "ZMAILBOXTYPEV2=1", "ZMAILBOXTYPEV2=NULL", "ZSPAMVERDICTDATA=x'01'",
      "ZSENSITIVITYANALYSISDATA=x'01'", "ZDATECREATED=4000000000", "ZDATECREATED='invalid'",
    ])
    func checkFlagsOnBothLayouts(assignment: String) throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      try setup(fixture)
      let source = fixture.source
      try ReaderFixture.database(source.database, "UPDATE ZSTOREDMESSAGE SET " + assignment)
      for indexed in [false, true] {
        if indexed {
          try ReaderFixture.database(
            source.database,
            """
            CREATE INDEX messages ON ZSTOREDMESSAGE(ZRECORDUUID);
            CREATE INDEX calls ON ZSTOREDMESSAGE(ZCALLUUID);
            """)
        }
        #expect(try source.entry(id: fixture.id) == nil)
        #expect(try source.page(cursor: nil).items.isEmpty)
        #expect(try source.identities(callIDs: [fixture.call]).isEmpty)
      }
    }

    @Test func sizeLimitIncludesExcludedDuplicates() throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      try setup(fixture)
      let source = fixture.source
      try ReaderFixture.database(
        source.database,
        """
        WITH RECURSIVE pad(n) AS (VALUES(2) UNION ALL SELECT n+1 FROM pad WHERE n<8192)
        INSERT INTO ZSTOREDMESSAGE(Z_PK,ZISSENSITIVE) SELECT n,1 FROM pad;
        """)
      #expect(try source.entry(id: fixture.id)?.id == fixture.id)
      try ReaderFixture.database(
        source.database, "INSERT INTO ZSTOREDMESSAGE(Z_PK,ZISSENSITIVE) VALUES(8193,1)")
      #expect(throws: ReaderError.tooLarge) { try source.entry(id: fixture.id) }
      #expect(throws: ReaderError.tooLarge) { try source.identities(callIDs: [fixture.call]) }
      #expect(throws: ReaderError.tooLarge) { try source.page(cursor: nil) }
    }
  }
#endif
