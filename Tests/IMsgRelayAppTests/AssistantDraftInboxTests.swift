import Foundation
import RelayMCP
import RelayReadModel
import Testing

@testable import IMsgRelayApp

@MainActor
struct AssistantDraftInboxTests {
  private let sender = MCPAssistantIdentity.local(token: UUID().uuidString)
  private let other = MCPAssistantIdentity.remote(deviceID: "synthetic", grantID: "other")
  private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
    UUID().uuidString)

  private func queue(_ store: AssistantMailStore, from identity: MCPAssistantIdentity, text: String)
    async throws
    -> AssistantMailRoute
  {
    let route = try await store.enable(
      sender: identity, senderName: "Same name", recipient: .draftInbox,
      recipientName: "Drafts on this Mac")
    try await store.send(from: identity, routeID: route.id, requestID: UUID(), text: text)
    return route
  }

  @Test func handoffPassesOnlyLiteralTextAndRequiresExplicitDismissal() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try AssistantMailStore(directory: directory)
    let text = "**Review**\nChoose the recipient yourself."
    _ = try await queue(store, from: other, text: "Other assistant")
    _ = try await queue(store, from: sender, text: text)
    let access = AssistantDraftAccess(store: store, sender: sender) { true }
    var actions: [AssistantDraftAccess.Action] = []
    func mock(_ action: AssistantDraftAccess.Action, _ body: String) {
      actions.append(action)
      #expect(body == text)
    }
    let pending = try await access.load()
    #expect(pending.map(\.text) == [text])
    let draft = try #require(pending.first)
    #expect(actions.isEmpty)
    try await access.perform(.messages, draft: draft, compose: mock)
    try await access.perform(.mail, draft: draft, compose: mock)
    #expect(try await access.load() == pending)
    try await access.perform(.dismiss, draft: draft, compose: mock)
    #expect(actions == [.messages, .mail])
    #expect(try await access.load().isEmpty)
    #expect(try await store.drafts(from: other).map(\.text) == ["Other assistant"])
    try await expectDenied(access, draft)
  }

  @Test func rechecksAuthorizationBeforePresentingOrDismissing() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try AssistantMailStore(directory: directory)
    let route = try await queue(store, from: sender, text: "Draft")
    let access = AssistantDraftAccess(store: store, sender: sender) { true }
    let pending = try await access.load()
    let draft = try #require(pending.first)
    try await expectDenied(AssistantDraftAccess(store: store, sender: other) { true }, draft)
    for choice in [AssistantDraftAccess.Action.messages, .mail, .dismiss] {
      var checks = 0
      let revoked = AssistantDraftAccess(store: store, sender: sender) {
        checks += 1
        return checks == 1
      }
      try await expectDenied(revoked, draft, actions: [choice])
      #expect(checks == 2)
    }
    try await store.reconcile([route], paused: [sender])
    try await expectDenied(access, draft)
    try await store.reconcile([route])
    #expect(try await access.load() == pending)
    try await store.revoke(sender)
    _ = try await queue(store, from: sender, text: "Draft")
    try await expectDenied(access, draft)
    #expect(try await access.load().count == 1)
  }

  private func expectDenied(
    _ access: AssistantDraftAccess, _ draft: AssistantMailMessage,
    actions: [AssistantDraftAccess.Action] = [.messages, .mail, .dismiss]
  ) async throws {
    for action in actions {
      do {
        try await access.perform(action, draft: draft) { _, _ in
          Issue.record("A stale draft reached the composer")
        }
        Issue.record("Stale draft action was accepted")
      } catch AssistantMailError.denied {}
    }
  }
}
