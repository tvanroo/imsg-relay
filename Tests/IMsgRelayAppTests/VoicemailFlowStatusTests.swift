import RelayCore
import Testing

@testable import IMsgRelayApp

struct VoicemailFlowStatusTests {
  private func state(
    _ restrictions: [CopyBlocker] = [], blocker: String? = nil, issue: String? = nil,
    starting: Bool = false, uncertain: Bool = false, review: Bool = false, pending: Int = 0
  ) -> VoicemailFlowStatus {
    .resolve(
      restrictions: restrictions, blocker: blocker, issue: issue, starting: starting,
      uncertain: uncertain, review: review, pending: pending)
  }

  @Test func routeAndAccountPausesLeadToDifferentControls() {
    let paused = state([.paused], blocker: "Enable this account.", review: true)
    #expect(paused.opensRoutes && paused.badge == "Paused")
    let denied = state([.paused, .destinationRefusal], uncertain: true)
    #expect(denied.opensRoutes && denied.badge == "Blocked")
    let account = state(blocker: "Reconnect this Google account.", issue: "stale")
    #expect(!account.opensRoutes)
    #expect(account.guidance == "Reconnect this Google account.")
  }

  @Test func aPartialScanNeverClaimsTheMailboxHasZeroPending() {
    #expect(VoicemailFlowStatus.copySummary(sent: 6, pending: 0, partial: true) == "6 sent")
    #expect(
      VoicemailFlowStatus.copySummary(sent: 6, pending: 0, partial: false) == "6 sent · 0 pending")
    #expect(
      VoicemailFlowStatus.copySummary(sent: 6, pending: 1, partial: true)
        == "6 sent · 1 pending in this batch")
  }

  @Test func setupAndReviewTakePrecedenceOverBacklog() {
    #expect(state(issue: "Check storage.", starting: true).guidance == "Check storage.")
    #expect(state(starting: true).badge == "Starting")
    let unresolved = state(uncertain: true, review: true, pending: 2)
    #expect(unresolved.badge == "Check Gmail" && !unresolved.opensRoutes)
    #expect(unresolved.guidance?.contains("before retrying") == true)
    #expect(state(review: true, pending: 1).badge == "Review")
    #expect(state(pending: 2).badge == "2 pending")
    #expect(state() == VoicemailFlowStatus(badge: "Enabled"))
  }
}
