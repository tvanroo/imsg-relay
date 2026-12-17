#if os(macOS)
  import Foundation
  import Testing
  @testable import RelayReadModel

  struct WhatsAppSampleTests {
    private func sample(quoted: Bool = true) throws -> WhatsAppSample {
      let pair = try WhatsAppReaderTests().fixture(quoted: quoted)
      let database = pair.0
      let info = database.appendingPathExtension("plist")
      defer {
        try? FileManager.default.removeItem(at: database)
        try? FileManager.default.removeItem(at: info)
      }
      let root = "/private/tmp/relay-whatsapp-" + UUID().uuidString
      let sample = try WhatsAppSample(path: root)
      let directory = sample.directory
      let before = directory.appendingPathComponent("before.sqlite")
      let after = directory.appendingPathComponent("after.sqlite")
      let bundle = directory.appendingPathComponent("Info.plist")
      let fm = FileManager.default
      try fm.createDirectory(
        at: directory, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
      do {
        try fm.copyItem(at: info, to: bundle)
        try fm.copyItem(at: database, to: before)
        try ReaderFixture.database(
          before,
          """
          UPDATE ZWACHATSESSION SET ZPARTNERNAME='Cedar Park' WHERE Z_PK=1;
          UPDATE ZWACHATSESSION SET ZPARTNERNAME='Summit Ridge' WHERE Z_PK=2;
          UPDATE ZWACHATSESSION SET ZPARTNERNAME='Harbor Team' WHERE Z_PK=3;
          UPDATE ZWAMESSAGE SET ZTEXT='fern lantern' WHERE Z_PK=1;
          UPDATE ZWAMESSAGE SET ZTEXT='poppy garden' WHERE Z_PK=2;
          UPDATE ZWAMESSAGE SET ZTEXT='river stones' WHERE Z_PK=3;
          INSERT INTO ZWAMESSAGE (Z_PK,ZCHATSESSION,ZSTANZAID,ZTEXT,ZISFROMME,ZFLAGS) VALUES
            (9,1,'m9','maple bench',1,16777280),
            (10,1,'m10','orchid basket',1,16777280),
            (11,1,'m11','linden leaf',1,16777280),
            (12,1,'m12','meadow brook',0,16777216);
          """)
        try fm.copyItem(at: before, to: after)
        try ReaderFixture.database(
          after,
          """
          UPDATE ZWACHATSESSION SET ZFLAGS=273 WHERE Z_PK=2;
          UPDATE ZWAMESSAGE SET ZFLAGS=16777288 WHERE Z_PK=10;
          UPDATE ZWAMESSAGE SET ZFLAGS=16777296, ZTEXT='willow pond' WHERE Z_PK=11;
          UPDATE ZWAMESSAGE SET ZFLAGS=16777217 WHERE Z_PK=12;
          INSERT INTO ZWAMESSAGE (ZCHATSESSION,ZSTANZAID,ZTEXT,ZFLAGS)
            VALUES (1,'m13','coral reef',16777218);
          """)
        for item in [bundle, before, after] {
          try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: item.path)
        }
        return sample
      } catch {
        try? fm.removeItem(at: directory)
        throw error
      }
    }

    @Test(arguments: [false, true])
    func twoSnapshotsThroughRealReader(quoted: Bool) async throws {
      let input = try sample(quoted: quoted)
      defer { try? FileManager.default.removeItem(at: input.directory) }
      let (layout, hidden) = try await input.verify()
      #expect(hidden == 4)
      #expect(layout.count == 64)
      #expect(!WhatsAppReader.productionLayouts.contains(layout))
    }

    @Test(arguments: [
      "UPDATE ZWACHATSESSION SET ZFLAGS=272 WHERE Z_PK=2",
      "UPDATE ZWAMESSAGE SET ZFLAGS=16777280 WHERE Z_PK=10",
      "UPDATE ZWAMESSAGE SET ZFLAGS=16777280 WHERE Z_PK=11",
      "UPDATE ZWAMESSAGE SET ZFLAGS=16777216 WHERE Z_PK=12",
      "UPDATE ZWAMESSAGE SET ZFLAGS=16777216 WHERE Z_PK=13",
      "UPDATE ZWAMESSAGE SET ZTEXT='wrong text' WHERE Z_PK=9",
      "UPDATE ZWAMESSAGE SET ZSTANZAID='new' WHERE Z_PK=3",
      "UPDATE Z_METADATA SET Z_UUID='AB5AC7CD-0A55-4890-8578-C4F5A60FC6BD'",
      "PRAGMA user_version=42",
      "DELETE FROM ZWAMESSAGE WHERE Z_PK IN (2,10,11,12)",
    ])
    func rejectsUnsafeOrInconsistentPair(change: String) async throws {
      let input = try sample()
      defer { try? FileManager.default.removeItem(at: input.directory) }
      try ReaderFixture.database(input.directory.appendingPathComponent("after.sqlite"), change)
      await #expect(throws: WhatsAppSampleFailure.self) { _ = try await input.verify() }
    }

    @Test func distinguishesMissingRowsFromReaderExclusions() async throws {
      let input = try sample()
      defer { try? FileManager.default.removeItem(at: input.directory) }
      try ReaderFixture.database(
        input.directory.appendingPathComponent("after.sqlite"),
        "DELETE FROM ZWAMESSAGE WHERE Z_PK=12; UPDATE ZWAMESSAGE SET ZSTANZAID='new' WHERE Z_PK=11;"
      )
      let result = try await input.verify()
      #expect(result.hiddenRows == 2)
    }

    @Test func rejectsOtherPathsBeforeOpening() {
      for path in ["/private/tmp", "before.sqlite", "/private/tmp/relay-whatsapp-../", "/tmp/test"]
      {
        #expect(throws: WhatsAppSampleFailure.directory) { _ = try WhatsAppSample(path: path) }
      }
    }

    @Test(arguments: ["sidecar", "symlink", "hardlink", "permissions", "sharedDirectory"])
    func refusesNonIsolatedFiles(problem: String) async throws {
      let input = try sample()
      defer { try? FileManager.default.removeItem(at: input.directory) }
      let fm = FileManager.default
      let first = input.directory.appendingPathComponent("before.sqlite")
      let second = input.directory.appendingPathComponent("after.sqlite")
      switch problem {
      case "symlink", "hardlink":
        try fm.removeItem(at: second)
        if problem == "symlink" {
          try fm.createSymbolicLink(at: second, withDestinationURL: first)
        } else {
          try fm.linkItem(at: first, to: second)
        }
      case "permissions":
        try fm.setAttributes([.posixPermissions: 0o640], ofItemAtPath: first.path)
      case "sharedDirectory":
        try fm.setAttributes([.posixPermissions: 0o750], ofItemAtPath: input.directory.path)
      default:
        try Data().write(to: input.directory.appendingPathComponent("after.sqlite-wal"))
      }
      await #expect(throws: (any Error).self) { _ = try await input.verify() }
    }
  }
#endif
