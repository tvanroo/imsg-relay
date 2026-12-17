import Foundation
import RelayReadModel
import Testing

@testable import IMsgRelayApp

struct AssistantReadControlsTests {
  @Test func editingSharedReadRequiresConfirmationAndCanBeCancelled() {
    let identity = MCPAssistantIdentity.local(token: UUID().uuidString)
    let policy = MCPPolicySnapshot(local: [.messages, .notes, .mail])
    let saved = AssistantDraft(local: identity, policy: policy)
    var draft = saved
    #expect(!draft.needsLocalConfirmation(saved: saved))
    draft.set(.search, for: .mail)
    #expect(!draft.needsLocalConfirmation(saved: saved))
    draft.changeRead(false, source: .messages, local: true)
    #expect(draft.needsLocalConfirmation(saved: saved))
    #expect(draft.legacy == [.notes])
    draft.chooseIndividualAccess(false, saved: saved)
    #expect(!draft.needsLocalConfirmation(saved: saved))
    #expect(draft.legacy == saved.legacy)
    #expect(draft.level(.mail) == .search)
    draft.chooseIndividualAccess(true, saved: saved)
    #expect(draft.needsLocalConfirmation(saved: saved))
    draft.setAll(false, grant: nil, policy: policy)
    #expect(draft.enabled.isEmpty)
    #expect(saved.legacy == [.notes, .messages])
  }

  @Test func individualReadCannotRestoreSharedModeOrChangeAnotherAssistant() throws {
    let a = MCPAssistantIdentity.local(token: UUID().uuidString)
    let b = MCPAssistantIdentity.local(token: UUID().uuidString)
    var policy = MCPPolicySnapshot(local: [.messages, .contacts], remote: [.contacts])
    policy.localAssistants = ["a": a, "b": b]
    try policy.enableIndividualLocalAccess()
    let saved = AssistantDraft(local: a, policy: policy)
    var draft = saved
    draft.chooseIndividualAccess(false, saved: saved)
    #expect(draft.individualLocalAccess)
    draft.changeRead(false, source: .messages, local: true)
    #expect(!draft.needsLocalConfirmation(saved: saved))
    try policy.setLocalReadSources(draft.legacy, for: a)
    #expect(policy.localReadSources(for: a) == [.contacts])
    #expect(policy.localReadSources(for: b) == [.contacts, .messages])
    #expect(policy.localReadSources(for: nil).isEmpty)
    #expect(policy.remote == [.contacts])
    var cloud = AssistantDraft()
    cloud.changeRead(true, source: .contacts, local: false)
    #expect(!cloud.individualLocalAccess)
    #expect(cloud.legacy == [.contacts])
  }
}
