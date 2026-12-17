import Foundation
import RelayMCP
import RelayReadModel
import Testing

@testable import IMsgRelayApp

@MainActor
struct AssistantPreviewTests {
  @Test func localPreviewsStaySeparateFromBulkReadsAndCloud() throws {
    let identity = MCPAssistantIdentity.local(token: UUID().uuidString)
    var policy = MCPPolicySnapshot(local: [.photos, .immich], remote: [.photos])
    policy.localAssistants[HarnessID.codexCLI.rawValue] = identity
    try policy.enableIndividualLocalAccess()
    policy.setRemotePreviewAllowed(true)
    var draft = AssistantDraft(local: identity, policy: policy)
    draft.setAll(true, grant: nil, policy: policy)
    #expect(draft.localPreviews.isEmpty)
    draft.changeLocalPreview(true, source: .photos)
    draft.changeLocalPreview(true, source: .messages)
    #expect(draft.localPreviews == [.photos])
    try draft.applyLocal(to: &policy, harness: .codexCLI, identity: identity, registering: false)
    policy.setRemotePreviewAllowed(false)
    var reopened = AssistantDraft(local: identity, policy: policy)
    #expect(reopened.localPreviews == [.photos])
    reopened.changeRead(false, source: .photos, local: true)
    reopened.setAll(true, grant: nil, policy: policy)
    #expect(reopened.localPreviews.isEmpty)
    reopened.changeLocalPreview(true, source: .immich)
    reopened.setAll(false, grant: nil, policy: policy)
    #expect(reopened.localPreviews.isEmpty)
    reopened.localPreviews = [.photos]
    #expect(!reopened.isValid)
  }

  @Test func sharedPreviewEditRequiresSeparationAndCanBeUndone() {
    let identity = MCPAssistantIdentity.local(token: UUID().uuidString)
    let policy = MCPPolicySnapshot(local: [.photos], photoPreviewAllowed: true)
    let saved = AssistantDraft(local: identity, policy: policy)
    #expect(saved.localPreviews == [.photos])
    var draft = saved
    draft.changeLocalPreview(false, source: .photos)
    #expect(draft.needsLocalConfirmation(saved: saved))
    draft.chooseIndividualAccess(false, saved: saved)
    #expect(draft == saved)
  }

  @Test func directPairingShowsOnlyImmediateReads() {
    var policy = MCPPolicySnapshot(
      local: [.photos, .messages, .mail, .notes], remote: [.messages, .mail],
      photoPreviewAllowed: true)
    let summary = AssistantSetupPrompt.directAccessSummary(policy)
    #expect(summary.contains("Messages") && !summary.contains("Mail"))
    #expect(!summary.contains("Notes") && !summary.contains("location"))
    policy.remote.insert(.photos)
    #expect(AssistantSetupPrompt.directAccessSummary(policy).contains("location"))
    policy.setRemotePreviewAllowed(false)
    #expect(!AssistantSetupPrompt.directAccessSummary(policy).contains("location"))
  }
}
