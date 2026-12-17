import Foundation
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

  @Test func retryConfirmationMustStillMatchTheMailboxConsentAndExactDelivery() {
    let revision = UUID()
    let pending = VoicemailRetryConfirmation(targetKey: "first", revision: revision, reference: "a")
    #expect(pending.matches(key: "first", revision: revision, reference: "a"))
    #expect(!pending.matches(key: "second", revision: revision, reference: "a"))
    #expect(!pending.matches(key: "first", revision: UUID(), reference: "a"))
    #expect(!pending.matches(key: "first", revision: nil, reference: "a"))
    #expect(!pending.matches(key: "first", revision: revision, reference: "b"))
    #expect(!pending.matches(key: "first", revision: revision, reference: nil))
  }

  @Test func failedActionsPointBackToTheCorrectDecision() {
    #expect(VoicemailReviewAction.preview.recovery.contains("preview"))
    #expect(VoicemailReviewAction.approve.recovery.contains("copying"))
    #expect(VoicemailReviewAction.resolve.recovery.contains("Check Gmail again"))
    #expect(VoicemailReviewAction.listen.recovery.contains("Copy transcripts only"))
    #expect(VoicemailReviewAction.decide.recovery.contains("Review the recording"))
  }

  @Test func previewSeparatesTheReadyTransferFromLaterCopies() {
    let mixed = VoicemailFlowStatus.historySummary(
      count: 5, waiting: 3, bytes: 1024, reviewAudio: true)
    #expect(mixed.contains("5 earlier voicemails"))
    #expect(mixed.contains("2 ready (about"))
    #expect(mixed.contains("3 waiting"))
    #expect(mixed.contains("Review eligible recordings"))
    let waiting = VoicemailFlowStatus.historySummary(
      count: 1, waiting: 1, bytes: 0, reviewAudio: false)
    #expect(waiting.contains("1 waiting"))
    #expect(waiting.contains("Transcripts only"))
    #expect(!waiting.contains("about") && !waiting.contains("0 ready"))
    let ready = VoicemailFlowStatus.historySummary(
      count: 1, waiting: 0, bytes: 1234, reviewAudio: false)
    #expect(ready.contains("1 ready") && !ready.contains("waiting"))
    let empty = VoicemailFlowStatus.historySummary(
      count: 0, waiting: 0, bytes: 0, reviewAudio: false)
    #expect(empty.contains("No earlier voicemails"))
  }

  @Test func copiesWithoutAudioArePartOfTheSentCount() {
    #expect(VoicemailFlowStatus.transcriptOnlySummary(0) == nil)
    #expect(
      VoicemailFlowStatus.transcriptOnlySummary(1)?.contains("1 sent copy has transcripts only")
        == true)
    #expect(
      VoicemailFlowStatus.transcriptOnlySummary(3)?.contains("3 sent copies have transcripts only")
        == true)
  }
}
