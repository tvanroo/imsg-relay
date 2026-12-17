import AppKit
import Foundation
import RelayCore
import RelayMCP
import RelayReadModel
import Testing

@testable import IMsgRelayApp

@MainActor
struct PairingReviewTests {
  private func withModel(
    panel: PairingReviewPanel? = nil, _ run: (RelayMCPViewModel) async throws -> Void
  ) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = MCPPolicyStore(fileURL: root.appendingPathComponent("policy.json"))
    let model = RelayMCPViewModel(
      policyStore: store,
      receiptStore: HarnessReceiptStore(fileURL: root.appendingPathComponent("receipts.json")),
      identityStore: DeviceIdentityStore(
        stateFileURL: root.appendingPathComponent("identity.json")),
      cloudClient: MockCloudBridgeClient(), tccChecker: StaticTCCAuthorizationChecker(),
      pairingPanel: panel)
    model.cloudState.deviceId = "mac"
    model.cloudState.selectedSlot = 1
    model.cloudState.cloudBridgeEnabled = true
    model.activeTunnelID = UUID()
    model.activeTunnelEndpointURL = model.activeEndpointResolution.apiOrigin
    model.isTunnelConnected = true
    defer {
      model.clearIncomingPairRequest()
      model.clearBrowserHandoff()
      model.clearPairingRequest()
      model.grantExpiryTask?.cancel()
    }
    try await run(model)
  }

  private func request(_ id: String, ttl: TimeInterval = 120) -> CloudPairingRequest {
    CloudPairingRequest(
      requestId: id, pairCode: "", clientId: "assistant", origin: "https://assistant.invalid",
      requestedSources: [], requestsPhotoPreview: false, expiresAt: Date().addingTimeInterval(ttl))
  }

  private func receive(_ model: RelayMCPViewModel, _ id: String) throws -> PairingReview {
    let tunnel = try #require(model.activeTunnelID)
    model.handleIncomingPairRequest(request(id), for: tunnel)
    return try #require(model.incomingReview)
  }

  @Test(arguments: [true, false])
  func bothDecisionsAndDismissalRequireTheDisplayedReview(approved: Bool) async throws {
    try await withModel { model in
      let first = try receive(model, "first")
      let second = try receive(model, "second")
      model.dismissIncomingPairRequest(first)
      await model.confirmIncomingPairing(first, approved: approved) { _, _, _ in
        Issue.record("Dispatched an obsolete decision")
      }
      #expect(model.incomingReview == second)
      var sends = 0
      await model.confirmIncomingPairing(second, approved: approved) { device, id, decision in
        #expect(device == "mac" && id == "second" && decision == approved)
        sends += 1
        await model.confirmIncomingPairing(second, approved: !approved) { _, _, _ in
          Issue.record("Dispatched twice")
        }
      }
      #expect(sends == 1)
      #expect(model.incomingReview == nil)
      #expect(model.grants.isEmpty)
      #expect(!model.isCloudBusy)
      #expect((model.browserHandoff == second) == approved)
      #expect((model.browserStep?.connectAction == "Connect Mac 1") == approved)
      #expect((model.browserHandoffTask != nil) == approved)
      if approved { #expect(model.cloudStatusMessage == nil) }
      _ = try receive(model, "third")
      #expect(model.cloudStatusMessage == nil)
      #expect(model.browserStep == nil && model.browserHandoffTask == nil)
    }
  }

  @Test(arguments: [0, 1, 2])
  func lateResponsesLeaveTheNewReviewAndCodeAlone(outcome: Int) async throws {
    try await withModel { model in
      let first = try receive(model, "first")
      let replacement = request("new")
      await model.confirmIncomingPairing(first, approved: true) { _, _, _ in
        model.activePairingRequest = replacement
        _ = try receive(model, "second")
        if outcome == 1 { throw CloudBridgeError.pairingExpired }
        if outcome == 2 { throw URLError(.timedOut) }
      }
      #expect(model.incomingReview?.request.requestId == "second")
      #expect(model.activePairingRequest == replacement)
      #expect(model.cloudStatusMessage == nil && model.cloudErrorMessage == nil)
      #expect(model.browserHandoff == nil)
    }
  }

  @Test func oldTunnelAndExpiredRequestsAreIgnored() async throws {
    try await withModel { model in
      let review = try receive(model, "first")
      model.handleIncomingPairRequest(request("obsolete"), for: UUID())
      model.handleIncomingPairRequest(request("expired", ttl: -1), for: review.tunnelID)
      #expect(model.incomingReview == review)
      await model.stopCloudTunnelNow()
      #expect(model.incomingReview == nil)
      model.handleIncomingPairRequest(request("old"), for: review.tunnelID)
      #expect(model.incomingReview == nil)
    }
  }

  @Test(arguments: 0...7)
  func changeOfContextBlocksConfirmation(change: Int) async throws {
    try await withModel { model in
      let review = try receive(model, "first")
      switch change {
      case 0: model.cloudState.deviceId = "other"
      case 1: model.cloudState.serverEpoch += 1
      case 2: model.activeTunnelID = UUID()
      case 3: model.cloudState.cloudBridgeEnabled = false
      case 4: model.policy.policyVersion += 1
      case 5: model.isSystemSleeping = true
      case 6: model.activeTunnelEndpointURL = nil
      default: model.isTornDown = true
      }
      await model.confirmIncomingPairing(review, approved: true) { _, _, _ in
        Issue.record("Decision crossed contexts")
      }
      #expect(model.browserHandoff == nil)
    }
  }

  @Test func browserCompletionRequiresANewGrantForThisAssistantAndMac() async throws {
    try await withModel { model in
      let review = try receive(model, "first")
      func grant(_ id: String, client: String = "assistant", device: String = "mac")
        -> CloudAuthorizedGrant
      {
        CloudAuthorizedGrant(
          grantId: id, clientId: client, clientName: "Assistant", deviceId: device,
          sources: [.messages], allowsPhotoPreview: false,
          expiresAt: Date().addingTimeInterval(300),
          isRevoked: false)
      }
      model.grants = [grant("existing")]
      await model.confirmIncomingPairing(review, approved: true) { _, _, _ in }
      model.grants += [grant("unrelated", client: "other"), grant("wrong-device", device: "other")]
      model.reconcileBrowserHandoff()
      #expect(model.browserHandoff == review)
      model.grants.append(grant("new"))
      model.reconcileBrowserHandoff()
      #expect(model.browserHandoff == nil)
      #expect(model.browserHandoffTask == nil && model.browserStep == nil)
      #expect(model.cloudStatusMessage == nil)
    }
  }

  @Test func browserGrantArrivingDuringConfirmationIsNotMistakenForAnOldGrant() async throws {
    try await withModel { model in
      let review = try receive(model, "first")
      await model.confirmIncomingPairing(review, approved: true) { _, _, _ in
        model.grants = [
          CloudAuthorizedGrant(
            grantId: "new", clientId: "assistant", clientName: "Assistant", deviceId: "mac",
            sources: [.messages], allowsPhotoPreview: false,
            expiresAt: Date().addingTimeInterval(300), isRevoked: false)
        ]
      }
      #expect(model.browserStep == nil && model.browserHandoffTask == nil)
      #expect(model.grants.map(\.grantId) == ["new"])
    }
  }

  @Test func hidingThePanelKeepsTheMatchingBrowserStepUntilExpiry() async throws {
    _ = NSApplication.shared
    let panel = PairingReviewPanel { _ in }
    try await withModel(panel: panel) { model in
      model.cloudState.selectedSlot = 2
      let review = try receive(model, "first")
      let before = model.policy
      await model.confirmIncomingPairing(review, approved: true) { _, _, _ in }
      panel.dismiss(review)
      #expect(panel.window == nil)
      #expect(model.browserStep?.connectAction == "Connect Mac 2")
      #expect(model.browserStep?.expiresAt == review.request.expiresAt)
      #expect(model.browserHandoffTask != nil)
      model.reconcileBrowserHandoff(at: review.request.expiresAt)
      #expect(model.browserStep == nil && model.browserHandoffTask == nil)
      #expect(model.policy == before && model.grants.isEmpty)
    }
  }

  @Test func failureCanRetryWithoutLeakingFeedbackIntoNextReview() async throws {
    try await withModel { model in
      let first = try receive(model, "first")
      await model.confirmIncomingPairing(first, approved: true) { _, _, _ in
        throw URLError(.timedOut)
      }
      #expect(model.incomingReview == first && model.cloudErrorMessage != nil)
      _ = try receive(model, "second")
      #expect(model.cloudErrorMessage == nil)
      model.cloudErrorMessage = "Different task"
      _ = try receive(model, "third")
      #expect(model.cloudErrorMessage == "Different task")
    }
  }

  @Test func reviewOpensOnceAndClosingDoesNotApprove() async throws {
    _ = NSApplication.shared
    var presentations = 0
    let panel = PairingReviewPanel { _ in presentations += 1 }
    try await withModel(panel: panel) { model in
      let tunnel = try #require(model.activeTunnelID)
      model.handleIncomingPairRequest(request("old"), for: UUID())
      model.handleIncomingPairRequest(request("expired", ttl: -1), for: tunnel)
      #expect(presentations == 0)
      let first = try receive(model, "first")
      #expect(panel.displayedID == first.id)
      let window = try #require(panel.window)
      #expect(window.title.contains("Mac Relay") && !window.isRestorable)
      #expect(window.defaultButtonCell == nil)
      window.close()
      #expect(panel.window == nil && model.incomingReview == first)
      #expect(model.grants.isEmpty && model.browserHandoff == nil)
      model.handleIncomingPairRequest(first.request, for: tunnel)
      #expect(presentations == 1 && panel.window == nil)
      let second = try receive(model, "second")
      #expect(presentations == 2 && panel.displayedID == second.id)
      let third = try receive(model, "third")
      panel.dismiss(second)
      #expect(presentations == 3 && panel.displayedID == third.id)
      await model.stopCloudTunnelNow()
      #expect(panel.window == nil)
    }
  }

  @Test(arguments: [true, false])
  func confirmedWindowOnlyWaitsForBrowserOnApproval(approved: Bool) async throws {
    _ = NSApplication.shared
    let panel = PairingReviewPanel { _ in }
    try await withModel(panel: panel) { model in
      let review = try receive(model, "first")
      await model.confirmIncomingPairing(review, approved: approved) { _, _, _ in
        throw URLError(.timedOut)
      }
      #expect(model.pairingNeedsRetry && panel.displayedID == review.id)
      await model.confirmIncomingPairing(review, approved: approved) { _, _, _ in }
      #expect((panel.displayedID == review.id) == approved)
      #expect(model.grants.isEmpty)
      model.clearBrowserHandoff()
      #expect(panel.window == nil)
    }
  }

  @Test func nativeCallbackNamesTheBrowserDeviceWithoutTrustingAClientName() async throws {
    try await withModel { model in
      let tunnel = try #require(model.activeTunnelID)
      let request = CloudPairingRequest(
        requestId: "native", pairCode: "", clientId: "Codex", origin: "http://127.0.0.1:49152",
        requestedSources: [], requestsPhotoPreview: false, expiresAt: Date().addingTimeInterval(120)
      )
      model.handleIncomingPairRequest(request, for: tunnel)
      let review = try #require(model.incomingReview)
      #expect(
        review.originCaption
          == "Local app on the device running your browser. App identity unverified.")
      #expect(review.request.origin == request.origin)
      #expect(model.grants.isEmpty)
    }
  }

  @Test func onlyExactGoogleOriginGetsAccountLinkingCaption() async throws {
    _ = NSApplication.shared
    let panel = PairingReviewPanel { _ in }
    try await withModel(panel: panel) { model in
      let tunnel = try #require(model.activeTunnelID)
      for suffix in ["", ".invalid", ":9443"] {
        let request = CloudPairingRequest(
          requestId: "test" + suffix, pairCode: "", clientId: "Gemini",
          origin: "https://oauth-redirect.googleusercontent.com" + suffix,
          requestedSources: [.messages], requestsPhotoPreview: false,
          expiresAt: Date().addingTimeInterval(120))
        model.handleIncomingPairRequest(request, for: tunnel)
        let review = try #require(model.incomingReview)
        #expect((review.originCaption == "Google account linking") == suffix.isEmpty)
        if suffix.isEmpty, let path = ProcessInfo.processInfo.environment["MACRELAY_PAIRING_RENDER"]
        {
          let window = try #require(panel.window)
          let host = try #require(window.contentView)
          window.appearance = NSAppearance(named: .darkAqua)
          host.layoutSubtreeIfNeeded()
          window.displayIfNeeded()
          let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
          host.cacheDisplay(in: host.bounds, to: bitmap)
          let image = try #require(bitmap.representation(using: .png, properties: [:]))
          try image.write(to: URL(fileURLWithPath: path).appendingPathComponent("pairing.png"))
        }
      }
    }
  }
}
