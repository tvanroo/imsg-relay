import Foundation
import IMsgRelayCore
import RelayReadModel
import Testing

@testable import IMsgRelayApp

@MainActor
struct VoicemailReviewTests {
  @Test func preferenceChangeWhileRunningDrainsAndRefreshesLatestChoice() async throws {
    let suite = "VoicemailReviewTests." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let controller = VoicemailGmailController(defaults: defaults)
    var account = GoogleDestination(isEnabled: true)
    account.config.userEmail = "synthetic@example.invalid"
    let target = VoicemailGmailController.Target(account: account, config: account.config)
    let original = VoicemailCopyConsent(reviewAudio: true)
    defaults.set(try JSONEncoder().encode(original), forKey: target.key)
    var runs: [VoicemailCopyConsent] = []
    await controller.refreshLatest(target) { current in
      runs.append(current)
      if runs.count == 1 {
        controller.changeReview(target, audio: false)
        #expect(controller.consent(target) != original)
        await controller.refreshLatest(target) { _ in
          Issue.record("Mailbox must not run a second insert concurrently")
        }
      }
    }
    #expect(runs.map(\.reviewAudio) == [true, false])
    #expect(runs.last?.since == original.since)
    #expect(runs.last == controller.consent(target))

    await controller.refreshLatest(target) { _ in
      controller.changeReview(target, audio: true)
      defaults.removeObject(forKey: target.key)
    }
    #expect(controller.consent(target) == nil)
  }
}
