import Foundation
import RelayCore
import RelayMCP
import RelayReadModel
import Testing

@testable import IMsgRelayApp

@MainActor
struct PairingReviewTests {
  private func withModel(_ run: (RelayMCPViewModel) async throws -> Void) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = MCPPolicyStore(fileURL: root.appendingPathComponent("policy.json"))
    let model = RelayMCPViewModel(
      policyStore: store,
      receiptStore: HarnessReceiptStore(fileURL: root.appendingPathComponent("receipts.json")),
      identityStore: DeviceIdentityStore(
        stateFileURL: root.appendingPathComponent("identity.json")),
      cloudClient: MockCloudBridgeClient(), tccChecker: StaticTCCAuthorizationChecker())
    model.cloudState.deviceId = "mac"
    model.cloudState.selectedSlot = 1
    model.cloudState.cloudBridgeEnabled = true
    model.activeTunnelID = UUID()
    model.activeTunnelEndpointURL = model.activeEndpointResolution.apiOrigin
    model.isTunnelConnected = true
    defer {
      model.clearIncomingPairRequest()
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
      #expect((model.cloudStatusMessage?.contains("browser") == true) == approved)
      _ = try receive(model, "third")
      #expect(model.cloudStatusMessage == nil)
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
      #expect(model.cloudStatusMessage == nil)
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
}
