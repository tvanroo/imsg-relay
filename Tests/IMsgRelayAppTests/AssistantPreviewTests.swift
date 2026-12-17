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

  @Test func newPromptsStartEmptyAndCannotBroadenWhenLimitsChange() {
    var policy = MCPPolicySnapshot(
      local: [.photos, .messages, .mail, .notes], remote: [.messages, .mail, .immich],
      photoPreviewAllowed: true)
    var draft = DirectPairingDraft()
    #expect(draft.access == CloudDirectAccess(sources: [], preview: false))
    draft.selectAll(true, in: policy)
    #expect(draft.access.sources == [.messages])
    draft.select(.mail, enabled: true, in: policy)
    draft.select(.immich, enabled: true, in: policy)
    draft.allowPreview(true, in: policy)
    #expect(draft.access == CloudDirectAccess(sources: [.messages], preview: false))
    policy.remote.insert(.photos)
    draft.reconcile(policy)
    #expect(draft.access.sources == [.messages])
    draft.selectAll(true, in: policy)
    #expect(draft.access.sources == [.messages, .photos] && !draft.access.preview)
    draft.allowPreview(true, in: policy)
    #expect(draft.access.preview)
    #expect(draft.summary.contains("location"))
    policy.setRemotePreviewAllowed(false)
    draft.reconcile(policy)
    policy.setRemotePreviewAllowed(true)
    draft.reconcile(policy)
    #expect(!draft.access.preview)
    policy.remote.remove(.messages)
    draft.reconcile(policy)
    #expect(draft.access.sources == [.photos])
    draft.selectAll(false, in: policy)
    #expect(draft == DirectPairingDraft())
  }

  @Test func directPreviewConsentDoesNotTransferToAnotherLibrary() {
    let policy = MCPPolicySnapshot(
      local: [.photos, .immich, .messages], remote: [.photos, .immich, .messages],
      photoPreviewAllowed: true)
    var draft = DirectPairingDraft()
    draft.select(.photos, enabled: true, in: policy)
    draft.allowPreview(true, in: policy)
    draft.select(.messages, enabled: true, in: policy)
    #expect(draft.access.preview)
    draft.select(.immich, enabled: true, in: policy)
    #expect(!draft.access.preview)
    draft.allowPreview(true, in: policy)
    draft.select(.immich, enabled: false, in: policy)
    draft.selectAll(true, in: policy)
    #expect(!draft.access.preview)
    draft.allowPreview(true, in: policy)
    draft.selectAll(false, in: policy)
    #expect(draft.access.sources.isEmpty && !draft.access.preview)
  }
}
