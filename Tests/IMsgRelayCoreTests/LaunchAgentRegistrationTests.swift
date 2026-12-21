#if os(macOS)
  import Foundation
  import ServiceManagement
  import Testing

  @testable import IMsgRelayCore

  @Suite("Launch at login readback")
  struct LaunchAgentRegistrationTests {
    @Test func defaultsAndSavedOptOut() throws {
      #expect(RelayConfig().launchAtLogin)
      let decoder = JSONDecoder()
      let missing = try decoder.decode(RelayConfig.self, from: Data("{}".utf8))
      #expect(missing.launchAtLogin)
      let saved = try JSONEncoder().encode(RelayConfig(launchAtLogin: false))
      let disabled = try decoder.decode(RelayConfig.self, from: saved)
      #expect(!disabled.launchAtLogin)
    }

    @Test func onlyRegisterInstalledAppOnce() {
      func eligible(
        enabled: Bool = true, handled: Bool = false, agent: Bool = false,
        status: SMAppService.Status = .notRegistered, id: String = "com.mac-relay.app",
        path: String = "/Applications/Mac Relay.app"
      ) -> Bool {
        LaunchAgentManager.shouldRegisterOnLaunch(
          enabled: enabled, alreadyHandled: handled, hasAgent: agent, status: status,
          bundleID: id, bundleURL: URL(fileURLWithPath: path),
          home: URL(fileURLWithPath: "/Users/example"))
      }
      #expect(eligible())
      #expect(eligible(path: "/Users/example/Applications/Mac Relay.app"))
      #expect(!eligible(enabled: false))
      #expect(!eligible(handled: true))
      #expect(!eligible(agent: true))
      #expect(!eligible(status: .enabled))
      #expect(!eligible(status: .requiresApproval))
      #expect(eligible(status: .notFound))
      #expect(!eligible(handled: true, status: .notFound))
      #expect(!eligible(id: "com.mac-relay.dev"))
      #expect(!eligible(path: "/Volumes/Installer/Mac Relay.app"))
      #expect(!eligible(path: "/Users/example/Downloads/Mac Relay.app"))
    }

    @Test func approvalIsIndependentOfConfiguration() {
      let current = URL(fileURLWithPath: "/synthetic/current")
      let legacy = URL(fileURLWithPath: "/synthetic/legacy")
      let cases: [(SMAppService.Status, LaunchAgentManager.Registration)] = [
        (.requiresApproval, .requiresApproval), (.enabled, .enabled),
        (.notFound, .unverified), (.notRegistered, .unverified),
      ]
      for file in [current, legacy] {
        for (status, expected) in cases {
          let actual = LaunchAgentManager.registration(
            plist: current, legacy: legacy, exists: { $0 == file },
            status: { url in
              #expect(url == file)
              return status
            })
          #expect(actual == expected)
        }
      }
      for present in [true, false] {
        let result = LaunchAgentManager.registration(
          plist: current, legacy: legacy, exists: { _ in present },
          status: { _ in
            Issue.record("No single login configuration to verify")
            return .enabled
          })
        #expect(result == (present ? .unverified : .off))
      }
    }
  }
#endif
