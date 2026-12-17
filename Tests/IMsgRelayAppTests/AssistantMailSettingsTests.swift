import Foundation
import RelayMCP
import RelayReadModel
import Testing

@testable import IMsgRelayApp

@MainActor
struct AssistantMailSettingsTests {
  let local = MessageConnection(
    id: .local(token: UUID().uuidString), hubID: "local/synthetic", name: "Local",
    supportsSend: true, supportsReceive: true)
  let remote = MessageConnection(
    id: .remote(deviceID: "mac", grantID: "grant"), hubID: "cloud/grant", name: "Remote",
    supportsSend: true, supportsReceive: true)

  @Test func bothPermissionsAndIndividualDirectionAreRequired() throws {
    let endpoints = [local, remote]
    var draft = AssistantMailSettings()
    draft.flows.append(MessageDirection(sender: local.id, recipient: remote.id, enabled: true))
    draft.flows.append(MessageDirection(sender: remote.id, recipient: local.id, enabled: false))
    #expect(draft.activeRoutes(in: endpoints).isEmpty)
    draft.setLimits(local.id, sends: true, receives: true)
    #expect(draft.activeRoutes(in: endpoints).isEmpty)
    draft.setLimits(remote.id, sends: true, receives: true)
    #expect(draft.activeRoutes(in: endpoints).map(\.sender) == [local.id])
    #expect(draft.activeRoutes(in: [remote]).isEmpty)
    let decoded = try JSONDecoder().decode(
      AssistantMailSettings.self, from: JSONEncoder().encode(draft))
    #expect(decoded == draft)
    draft.flows[1].enabled = true
    #expect(draft.activeRoutes(in: endpoints).count == 2)
    draft.setLimits(remote.id, sends: true, receives: false)
    draft.setLimits(remote.id, sends: true, receives: true)
    #expect(draft.activeRoutes(in: endpoints).map(\.sender) == [remote.id])
    #expect(!draft.flows[0].enabled)
  }

  @Test func legacyGrantsAndReplacementsCannotInheritDirections() {
    let legacy = MessageConnection(
      id: remote.id, hubID: remote.hubID, name: remote.name,
      supportsSend: false, supportsReceive: false)
    let replacement = MessageConnection(
      id: .remote(deviceID: "mac", grantID: "replacement"), hubID: "cloud/replacement",
      name: remote.name, supportsSend: true, supportsReceive: true)
    var draft = AssistantMailSettings(send: [local.id], receive: [remote.id])
    draft.flows = [MessageDirection(sender: local.id, recipient: remote.id, enabled: true)]
    #expect(draft.activeRoutes(in: [local, legacy]).isEmpty)
    #expect(draft.activeRoutes(in: [local, replacement]).isEmpty)
    draft.prune(keeping: [local.id, replacement.id])
    #expect(draft.flows.isEmpty)
    #expect(draft.receive.isEmpty)
    #expect(draft.summary(replacement.id) == "Off")
  }

  @Test func offlineLaunchPreservesOnlyPausedRoutesAndConfirmedRevocationPurgesThem() {
    var draft = AssistantMailSettings(send: [local.id], receive: [remote.id])
    draft.flows = [MessageDirection(sender: local.id, recipient: remote.id, enabled: true)]
    let offline = draft.deliveryPlan(
      connections: [local], local: [local.id], awaitingCloud: true, online: false)
    #expect(offline.routes.count == 1)
    #expect(offline.paused == [remote.id])
    let online = draft.deliveryPlan(
      connections: [local, remote], local: [local.id], awaitingCloud: false, online: true)
    #expect(online.routes.count == 1)
    #expect(online.paused.isEmpty)
    let revoked = draft.deliveryPlan(
      connections: [local], local: [local.id], awaitingCloud: false, online: true)
    #expect(revoked.routes.isEmpty)
    #expect(draft.flows.isEmpty)
    #expect(draft.receive.isEmpty)
  }

  @Test func offlineRestartKeepsDisabledDirectionsWithoutRegrantingAccess() throws {
    let saved = AssistantMailSettings(flows: [
      MessageDirection(sender: local.id, recipient: remote.id, enabled: false),
      MessageDirection(sender: remote.id, recipient: local.id, enabled: false),
    ])
    var restored = try JSONDecoder().decode(
      AssistantMailSettings.self, from: JSONEncoder().encode(saved))
    let waiting = restored.deliveryPlan(
      connections: [local], local: [local.id], awaitingCloud: true, online: false)
    #expect(waiting.routes.isEmpty && restored == saved)
    let confirmed = restored.deliveryPlan(
      connections: [local, remote], local: [local.id], awaitingCloud: false, online: true)
    #expect(confirmed.routes.isEmpty && restored == saved)
    _ = restored.deliveryPlan(
      connections: [local], local: [local.id], awaitingCloud: false, online: true)
    #expect(restored.flows.isEmpty)
  }

  @Test func bulkReadChangesNeverGrantMessaging() {
    let policy = MCPPolicySnapshot(local: [.messages], remote: [.messages])
    var draft = DirectPairingDraft()
    draft.selectAll(true, in: policy)
    #expect(!draft.allowsMail)
    draft.mail(send: true, receive: false)
    draft.selectAll(false, in: policy)
    #expect(draft.access.sources.isEmpty)
    #expect(draft.access.assistantSend)
    #expect(!draft.access.assistantReceive)
    draft.reconcile(policy)
    #expect(draft.summary.contains("Send notes and drafts"))
    draft.mail(send: false, receive: true)
    #expect(!draft.access.assistantSend)
    #expect(draft.access.assistantReceive)
  }

  @Test func messagingOnlyPromptDoesNotRequestExtraSourceAccess() throws {
    let request = CloudPairingRequest(
      requestId: "synthetic", pairCode: "mrx1-test-only-demo", clientId: "assistant",
      origin: "https://example.invalid", requestedSources: [], requestsPhotoPreview: false,
      expiresAt: Date().addingTimeInterval(60), requestsAssistantReceive: true, oneTime: true)
    let prompt = try #require(
      AssistantSetupPrompt.make(endpoint: "https://example.invalid/mcp", docs: "", request: request)
    )
    #expect(prompt.contains("assistant:receive"))
    #expect(!prompt.contains("assistant:send"))
    #expect(!prompt.contains("Edit access"))
    #expect(prompt.contains("New flow"))
    #expect(prompt.contains("Do not send, collect or acknowledge"))
  }

  @Test func endpointNamesAreBoundedAndKeepTheGrantSuffix() {
    let suffix = " · Cloud abcdef12"
    let name = MessageConnection.label("\n" + String(repeating: "🌅", count: 100), suffix: suffix)
    #expect(name.utf8.count <= 160)
    #expect(!name.contains("\n"))
    #expect(name.hasSuffix(suffix))
  }

  @Test("No sending blocks every outgoing route, stale requests and drafts, including on restart")
  func restrictOutbound() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try AssistantMailStore(directory: folder)
    let connections = [local, remote, .drafts]
    var settings = AssistantMailSettings(
      send: [local.id, remote.id], receive: [local.id, remote.id])
    settings.flows = [
      MessageDirection(sender: local.id, recipient: .draftInbox, enabled: true),
      MessageDirection(sender: local.id, recipient: remote.id, enabled: true),
      MessageDirection(sender: remote.id, recipient: local.id, enabled: true),
      MessageDirection(sender: remote.id, recipient: .draftInbox, enabled: true),
    ]
    let first = try await store.reconcile(settings.activeRoutes(in: connections), paused: [])
    #expect(first.count == 4)
    let outgoing = first.filter { $0.sender == local.id }
    let request = UUID()
    for route in first {
      try await store.send(
        from: route.sender, routeID: route.id, requestID: request, text: "Synthetic")
    }
    let own = try await store.drafts(from: local.id)
    let other = try await store.drafts(from: remote.id)
    #expect(own.count == 1 && other.count == 1 && own != other)
    settings.setLimits(local.id, sends: false, receives: true)
    let restored = try JSONDecoder().decode(
      AssistantMailSettings.self, from: JSONEncoder().encode(settings))
    _ = try await store.reconcile(restored.activeRoutes(in: connections), paused: [])
    let reopened = try AssistantMailStore(directory: folder)
    #expect(try await reopened.outgoing(for: local.id).isEmpty)
    #expect(try await reopened.inbox(for: local.id).count == 1)
    #expect(try await reopened.drafts(from: local.id).isEmpty)
    #expect(try await reopened.drafts(from: remote.id) == other)
    for route in outgoing {
      for retry in [request, UUID()] {
        await #expect(throws: AssistantMailError.denied) {
          try await reopened.send(
            from: route.sender, routeID: route.id, requestID: retry, text: "Synthetic")
        }
      }
    }
    settings.setLimits(local.id, sends: true, receives: true)
    #expect(settings.activeRoutes(in: connections).allSatisfy { $0.sender != local.id })
    await #expect(throws: AssistantMailError.invalidInput) {
      try await reopened.enable(
        sender: .draftInbox, senderName: "Drafts", recipient: self.local.id, recipientName: "Test")
    }
  }
}
