import AppKit
import Foundation
import RelayMCP
import RelayReadModel
import Testing

@testable import IMsgRelayApp

extension PairingReviewTests {
  @Test func geminiNameFollowsGrantAcrossApprovalFlowsAndMessages() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try AssistantMailStore(directory: directory)
    try await withModel(mailStore: store) { model in
      model.isUsingMockCloudClient = false
      let tunnel = try #require(model.activeTunnelID)
      func incoming(_ id: String, hint: String? = nil) -> CloudPairingRequest {
        CloudPairingRequest(
          requestId: id, pairCode: "", clientId: "google",
          origin: "https://oauth-redirect.googleusercontent.com",
          requestedSources: [.notes], requestsPhotoPreview: false,
          expiresAt: Date().addingTimeInterval(120), grantId: id, clientName: hint)
      }
      model.policy = try model.policyStore.update {
        $0.local = [.notes]
        $0.remote = [.notes]
      }
      let first = incoming("first", hint: "Gemini")
      model.handleIncomingPairRequest(first, for: tunnel)
      #expect(model.pairingNickname == "Gemini")
      model.pairingNickname = "Gemini Personal"
      model.handleIncomingPairRequest(first, for: tunnel)
      #expect(model.pairingNickname == "Gemini Personal")
      let review = try #require(model.incomingReview)
      model.pairingSelection = PairingSelection(catalog: [:], available: [.notes])
      await model.confirmAccess(review, approved: true) { _, _, access in
        #expect(access.sources == [.notes])
        return "first"
      }
      func grant(_ id: String) -> CloudAuthorizedGrant {
        CloudAuthorizedGrant(
          grantId: id, clientId: "google", clientName: "Google", deviceId: "mac",
          sources: [.notes], allowsPhotoPreview: false, expiresAt: .distantFuture,
          catalogRevision: 2, allowsAssistantSend: true, allowsAssistantReceive: true)
      }
      let a = grant("first")
      let b = grant("second")
      #expect(model.nickname(for: a) == "Gemini Personal")
      model.grants = [a]
      model.renameConnection(a, to: "Gemini")
      model.handleIncomingPairRequest(incoming("second"), for: tunnel)
      #expect(model.pairingNickname == "Gemini 2")
      model.clearIncomingPairRequest()
      model.grants = [a, b]
      model.renameConnection(b, to: "Gemini Work")
      model.mailSettings.send = [a.identity]
      model.mailSettings.receive = [b.identity]
      model.mailSettings.flows = [
        MessageDirection(sender: a.identity, recipient: b.identity, enabled: true)
      ]
      model.mailReady = true
      model.reconcileAssistantMail()
      await model.mailUpdate?.value
      // Mock tunnels stay offline. Resume the same directions in the isolated
      // test store to inspect the route names and stable ID after each edit.
      #expect(try await store.routes().isEmpty)
      let before = try #require(
        try await store.reconcile(
          model.mailSettings.activeRoutes(in: model.messageConnections)
        ).first)
      let generation = model.mailGeneration
      let settings = model.mailSettings
      model.renameConnection(a, to: "Gemini Personal")
      await model.mailUpdate?.value
      #expect(model.mailGeneration != generation)
      #expect(try await store.routes().isEmpty)
      let after = try #require(
        try await store.reconcile(
          model.mailSettings.activeRoutes(in: model.messageConnections)
        ).first)
      #expect(before.id == after.id)
      #expect(model.assistantMailRows().first?.title == after.senderName)
      #expect(model.assistantMailRows().first?.destination == after.recipientName)
      _ = try await store.send(
        from: a.identity, routeID: after.id, requestID: UUID(), text: "Synthetic note")
      #expect(try await store.inbox(for: b.identity).first?.senderName == after.senderName)
      #expect(after.senderName == "Gemini Personal · Cloud first")
      #expect(after.recipientName == "Gemini Work · Cloud second")
      #expect(model.messageConnections.first { $0.id == a.identity }?.name == after.senderName)
      #expect(model.assistantAccess(for: a).displayLabel.hasPrefix("Gemini Personal · "))
      #expect(model.mailSettings == settings)
      #expect(model.grants == [a, b])
      model.mailReady = false
    }
  }

  @Test func supersededPollKeepsNewerConfirmationButCurrentFailurePausesMail() async throws {
    try await withModel { model in
      model.mailCloudConfirmed = true
      model.mailGrantExpiry = Task { try? await Task.sleep(for: .seconds(90)) }
      defer { model.mailGrantExpiry?.cancel() }
      await model.refreshMailConfirmation {
        model.mailGrantExpiry?.cancel()
        model.mailGrantExpiry = Task { try? await Task.sleep(for: .seconds(90)) }
        return false
      }
      #expect(model.mailCloudConfirmed)
      await model.refreshMailConfirmation { false }
      #expect(!model.mailCloudConfirmed)
    }
  }

  @Test func invalidClientHintsLeaveTheNameEmpty() async throws {
    try await withModel { model in
      for hint in [
        "", "a\nb", "a\u{202E}b", "Unnamed client", String(repeating: "x", count: 33),
        "https://example.org", "Muse",
      ] {
        let request = CloudPairingRequest(
          requestId: "new", pairCode: "", clientId: "other", origin: "https://assistant.invalid",
          requestedSources: [], requestsPhotoPreview: false, expiresAt: .distantFuture,
          grantId: "other", clientName: hint)
        #expect(model.suggestedName(for: request) == (hint == "Muse" ? hint : ""))
      }
    }
  }

  @Test func onlyExactGoogleOriginGetsAccountLinkingCaption() async throws {
    _ = NSApplication.shared
    let panel = PairingReviewPanel { _ in }
    try await withModel(panel: panel) { model in
      let tunnel = try #require(model.activeTunnelID)
      model.policy = try model.policyStore.update {
        $0.local = [.notes]
        $0.remote = [.notes]
      }
      for suffix in ["", ".invalid", ":9443"] {
        let request = CloudPairingRequest(
          requestId: "test" + suffix, pairCode: "", clientId: "Gemini",
          origin: "https://oauth-redirect.googleusercontent.com" + suffix,
          requestedSources: [.notes], requestsPhotoPreview: false,
          expiresAt: Date().addingTimeInterval(120), grantId: "example-12345678")
        model.handleIncomingPairRequest(request, for: tunnel)
        let review = try #require(model.incomingReview)
        #expect(model.pairingNickname == (suffix.isEmpty ? "Gemini" : ""))
        #expect((review.originCaption == "Google account linking") == suffix.isEmpty)
        if suffix.isEmpty, let path = ProcessInfo.processInfo.environment["MACRELAY_PAIRING_RENDER"]
        {
          model.pairingSelection = PairingSelection(catalog: [:], available: [.notes])
          try renderApproval(panel, path: path)
        }
      }
    }
  }
}
