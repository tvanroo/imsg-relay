#if os(macOS)
  import Foundation
  import ServiceManagement
  import Testing

  @testable import IMsgRelayCore

  @Suite("Launch at login readback")
  struct LaunchAgentRegistrationTests {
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
