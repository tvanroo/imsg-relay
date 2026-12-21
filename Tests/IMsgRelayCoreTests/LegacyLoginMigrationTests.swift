#if os(macOS)
  import Foundation
  import ServiceManagement
  import Testing
  @testable import IMsgRelayCore

  @Suite("Legacy app login migration")
  struct LegacyLoginMigrationTests {
    struct Failure: Error {}
    private let path = "/Applications/iMsg Relay.app/Contents/MacOS/IMsgRelayApp"

    @Test func migration() throws {
      let files = FileManager.default
      let home = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try files.createDirectory(at: home, withIntermediateDirectories: true)
      defer { try? files.removeItem(at: home) }
      let old = home.appendingPathComponent("old.plist")
      let backup = home.appendingPathComponent("backup/old.plist")
      func write(_ args: [String], extra: [String: Any] = [:]) throws {
        var job: [String: Any] = [
          "Label": LaunchAgentManager.legacyLabel, "RunAtLoad": true,
          "ProgramArguments": args, "KeepAlive": ["SuccessfulExit": false],
        ]
        job.merge(extra) { _, new in new }
        try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0)
          .write(to: old)
      }
      var native = SMAppService.Status.notRegistered
      var requests = 0
      var removals = 0
      func run(
        _ previous: SMAppService.Status = .enabled,
        result: SMAppService.Status = .enabled, fail: Bool = false
      ) throws {
        try LaunchAgentManager.migrateLegacy(
          legacy: old, home: home, archive: backup, oldStatus: previous,
          status: { native },
          register: {
            requests += 1
            if result == .notFound { throw Failure() }
            native = result
          },
          unload: {
            if fail { throw Failure() }
            removals += 1
          })
      }
      try write([path])
      for state: SMAppService.Status in [.requiresApproval, .notFound, .notRegistered] {
        try run(state)
      }
      try write(["/usr/local/bin/imsg", "relay", "run"])
      try run()
      try write([path], extra: ["Disabled": true])
      try run()
      try write([path], extra: ["StartInterval": 20])
      try run()
      try write([path], extra: ["Label": "another.job"])
      try run()
      #expect(requests == 0)
      try write([home.path + path])
      let original = try Data(contentsOf: old)
      #expect(throws: Failure.self) { try run(result: .notFound) }
      try run(result: .requiresApproval)
      #expect(try Data(contentsOf: old) == original)
      #expect(removals == 0)
      native = .enabled
      #expect(throws: Failure.self) { try run(fail: true) }
      #expect(try Data(contentsOf: old) == original)
      try run()
      #expect(requests == 2)
      #expect(removals == 1)
      #expect(try Data(contentsOf: backup) == original)
      #expect(!files.fileExists(atPath: old.path))
      try files.removeItem(at: backup)
      try write([path])
      native = .notRegistered
      try run()
      #expect(requests == 3)
      #expect(removals == 2)
      #expect(!files.fileExists(atPath: old.path))
    }
  }
#endif
