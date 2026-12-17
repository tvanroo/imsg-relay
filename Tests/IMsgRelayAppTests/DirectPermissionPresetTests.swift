import RelayMCP
import RelayReadModel
import Testing

@testable import IMsgRelayApp

@Suite("Starting permissions for direct connections")
struct DirectPermissionPresetTests {
  private let policy = MCPPolicySnapshot(
    local: [.messages, .photos, .immich, .contacts, .mail, .folders],
    remote: [.messages, .photos, .immich, .mail, .folders],
    photoPreviewAllowed: true)

  @Test func namesMatchWhatAssistantsCanDo() {
    #expect(AssistantPermissionPreset.readOnly.title == "Read only")
    #expect(AssistantPermissionPreset.noSending.title == "Read & receive notes")
    #expect(AssistantPermissionPreset.fullAccess.title == "Full access · You press Send")
    #expect(AssistantPermissionPreset.fullAccess.description.contains("approved assistants"))
    #expect(AssistantPermissionPreset.fullAccess.description.contains("prepare drafts"))
  }

  @Test func noDefaultOrAutomaticExpansion() {
    var draft = DirectPairingDraft()
    draft.reconcile(policy)
    #expect(draft.selectedPreset(in: policy) == nil)
    #expect(!draft.isCustomized(in: policy))
    #expect(draft.access == CloudDirectAccess(sources: [], preview: false))
    draft.select(.messages, enabled: true, in: policy)
    #expect(draft.isCustomized(in: policy))
    #expect(draft.access == CloudDirectAccess(sources: [.messages], preview: false))
  }

  @Test func choicesReplaceAllPreviousExceptions() {
    var draft = DirectPairingDraft()
    let reads: Set<MCPSource> = [.messages, .photos, .immich]
    draft.apply(.fullAccess, in: policy)
    #expect(draft.selectedPreset(in: policy) == .fullAccess)
    #expect(
      draft.access
        == CloudDirectAccess(
          sources: reads, preview: true, assistantSend: true, assistantReceive: true))
    #expect(draft.summary.contains("location"))
    draft.apply(.noSending, in: policy)
    #expect(draft.selectedPreset(in: policy) == .noSending)
    #expect(
      draft.access == CloudDirectAccess(sources: reads, preview: false, assistantReceive: true))
    #expect(!draft.summary.contains("Share assistant notes and prepare drafts"))
    draft.apply(.readOnly, in: policy)
    #expect(draft.selectedPreset(in: policy) == .readOnly)
    #expect(draft.access == CloudDirectAccess(sources: reads, preview: false))
    #expect(!draft.isCustomized(in: policy))
    let before = draft.access
    draft.customize()
    #expect(draft.access == before)
    #expect(draft.isCustomized(in: policy))
  }

  @Test func changedRightsAreVisibleAndResetAfterCopy() {
    var draft = DirectPairingDraft()
    draft.apply(.readOnly, in: policy)
    draft.mail(send: true, receive: false)
    #expect(draft.isCustomized(in: policy))
    #expect(draft.selectedPreset(in: policy) == nil)
    draft.mail(send: false, receive: false)
    #expect(draft.selectedPreset(in: policy) == .readOnly)
    draft.allowPreview(true, in: policy)
    #expect(draft.isCustomized(in: policy))
    draft.select(.immich, enabled: false, in: policy)
    #expect(!draft.access.preview)
    #expect(draft.isCustomized(in: policy))
    let receipt = draft.finishCopy()
    #expect(receipt.contains("Messages"))
    #expect(!receipt.contains("Immich"))
    #expect(draft == DirectPairingDraft())
  }

  @Test func cloudLimitsCannotAutoGrantOrTransferPhotoAccess() {
    var limited = policy
    limited.remote.remove(.immich)
    var draft = DirectPairingDraft()
    draft.apply(.fullAccess, in: limited)
    #expect(draft.access.preview)
    draft.reconcile(policy)
    #expect(draft.isCustomized(in: policy))
    #expect(!draft.access.sources.contains(.immich))
    draft.select(.immich, enabled: true, in: policy)
    #expect(!draft.access.preview)
    #expect(draft.isCustomized(in: policy))
    var blocked = policy
    blocked.setRemotePreviewAllowed(false)
    draft.apply(.fullAccess, in: blocked)
    #expect(!draft.access.preview)
    draft.reconcile(policy)
    #expect(!draft.access.preview)
    #expect(draft.isCustomized(in: policy))
    draft.apply(.fullAccess, in: policy)
    draft.reconcile(blocked)
    draft.reconcile(policy)
    #expect(!draft.access.preview)
  }

  @Test func messagingNeedsNoMacData() {
    let restricted = MCPPolicySnapshot(local: [.mail], remote: [.mail])
    var draft = DirectPairingDraft()
    draft.apply(.readOnly, in: restricted)
    #expect(draft.access == CloudDirectAccess(sources: [], preview: false))
    draft.apply(.noSending, in: restricted)
    #expect(draft.access == CloudDirectAccess(sources: [], preview: false, assistantReceive: true))
    draft.apply(.fullAccess, in: restricted)
    #expect(
      draft.access
        == CloudDirectAccess(
          sources: [], preview: false, assistantSend: true, assistantReceive: true))
    let receipt = draft.finishCopy()
    #expect(receipt.contains("No sources shared"))
    #expect(receipt.contains("Share assistant notes and prepare drafts"))
    #expect(draft == DirectPairingDraft())
  }
}
