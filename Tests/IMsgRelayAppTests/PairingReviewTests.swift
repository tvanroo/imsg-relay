import AppKit
import CryptoKit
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
      userDefaults: UserDefaults(suiteName: UUID().uuidString)!, pairingPanel: panel)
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
      #expect(model.pendingAssistantApproval == nil)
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
}

extension PairingReviewTests {
  @Test func overviewCanReopenOnlyTheLiveApproval() async throws {
    _ = NSApplication.shared
    var presentations = 0
    let panel = PairingReviewPanel { _ in presentations += 1 }
    try await withModel(panel: panel) { model in
      #expect(model.pendingAssistantApproval == nil)
      let first = try receive(model, "first")
      panel.dismiss(first)
      #expect(model.pendingAssistantApproval == first)
      panel.reopen(first, model: model)
      let reopened = try #require(panel.window)
      panel.reopen(first, model: model)
      #expect(panel.window === reopened && presentations == 3)
      let second = try receive(model, "second")
      panel.dismiss(second)
      panel.reopen(first, model: model)
      #expect(panel.window == nil && model.pendingAssistantApproval == second)
      model.incomingPairSecondsRemaining = 0
      panel.reopen(second, model: model)
      #expect(panel.window == nil && model.pendingAssistantApproval == nil)
      #expect(model.grants.isEmpty && model.browserHandoff == nil)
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
        #expect((review.originCaption == "Google account linking") == suffix.isEmpty)
        if suffix.isEmpty, let path = ProcessInfo.processInfo.environment["MACRELAY_PAIRING_RENDER"]
        {
          model.pairingNickname = "Gemini Personal"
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

extension PairingReviewTests {
  @Test(arguments: [true, false])
  func oneApprovalBindsLocalResourcesOnlyToConfirmedGrant(matches: Bool) async throws {
    try await withModel { model in
      let grant = UUID().uuidString.lowercased()
      let request = CloudPairingRequest(
        requestId: "review", pairCode: "", clientId: "assistant",
        origin: "https://assistant.invalid",
        requestedSources: [.mail], requestsPhotoPreview: false,
        expiresAt: Date().addingTimeInterval(90),
        grantId: grant, requestedContentSources: [.mail])
      model.policy = try model.policyStore.update {
        $0.local = [.mail]
        $0.remote = [.mail]
        $0.localContentSources = [.mail]
        $0.remoteContentSources = [.mail]
      }
      let review = PairingReview(
        request: request, deviceID: "mac",
        tunnelID: try #require(model.activeTunnelID),
        endpoint: try #require(model.activeTunnelEndpointURL),
        epoch: model.cloudState.serverEpoch, policyVersion: model.policy.policyVersion)
      model.incomingReview = review
      model.pairingSelection = PairingSelection(
        preset: .fullAccess,
        catalog: [
          .mail: [MCPReaderResource(id: "synthetic", title: "Mailbox")]
        ], available: [.mail])
      for invalid in ["", "  ", "a\nb", String(repeating: "a", count: 33)] {
        model.pairingNickname = invalid
        #expect(model.validatedPairingNickname == nil)
        await model.confirmAccess(review, approved: true) { _, _, _ in
          Issue.record("Dispatched an unnamed approval")
          return grant
        }
      }
      model.pairingNickname = "  Gemini Personal  "
      await model.confirmAccess(review, approved: true) { _, _, access in
        #expect(access.sources == [.mail])
        #expect(access.contentSources == [.mail])
        #expect(!access.preview && !access.assistantReceive && !access.assistantSend)
        return matches ? grant : UUID().uuidString.lowercased()
      }
      let identity = MCPAssistantIdentity.remote(deviceID: "mac", grantID: grant)
      let policy = model.policyStore.reload()
      let connection = CloudAuthorizedGrant(
        grantId: grant, clientId: "assistant", clientName: "Assistant", deviceId: "mac",
        sources: [.mail], allowsPhotoPreview: false, expiresAt: .distantFuture,
        grantRevision: 1, catalogRevision: 2)
      #expect(model.nickname(for: connection) == (matches ? "Gemini Personal" : ""))
      #expect(model.pairingNickname.isEmpty)
      let state = CloudAssistantAccess(
        grant: connection, policy: policy, deviceID: "mac", now: Date())
      #expect(state.state == (matches ? .ready : .missingSelection))
      #expect(state.badge(bridge: "Connected") == (matches ? "Connected" : "Missing selection"))
      #expect((state.state == .ready) == matches)
      #expect((model.browserHandoff == review) == matches)
      #expect(policy.grantRevision(for: identity) == (matches ? 1 : nil))
      #expect(
        policy.selections(for: identity)[.mail]?.resourceIDs == (matches ? ["synthetic"] : nil))
    }
  }
}

extension PairingReviewTests {
  private func scopedRequest(_ reference: String? = nil) -> CloudPairingRequest {
    CloudPairingRequest(
      requestId: "setup", pairCode: "", clientId: "assistant", origin: "https://assistant.invalid",
      requestedSources: [.mail, .photos], requestsPhotoPreview: true,
      expiresAt: Date().addingTimeInterval(90), requestsAssistantSend: true,
      requestsAssistantReceive: true, oneTime: true, grantId: UUID().uuidString.lowercased(),
      requestedContentSources: [.mail], setupReference: reference)
  }

  private func scopedReview(_ model: RelayMCPViewModel, reference: String? = nil) throws
    -> PairingReview
  {
    PairingReview(
      request: scopedRequest(reference), deviceID: "mac",
      tunnelID: try #require(model.activeTunnelID),
      endpoint: try #require(model.activeTunnelEndpointURL),
      epoch: model.cloudState.serverEpoch, policyVersion: model.policy.policyVersion)
  }

  @Test func onlyTheSignedReferenceCanRestoreAPresetAfterActivation() async throws {
    try await withModel { model in
      model.policy = MCPPolicySnapshot(local: [.photos], remote: [.photos])
      let receipt = String(repeating: "a", count: 64)
      let reference = SHA256.hash(data: Data(receipt.utf8)).map { String(format: "%02x", $0) }
        .joined()
      let link = try BrowserSetup(
        endpoint: "https://mcp.mac-relay.com/mcp",
        response: .init(
          reference: reference, receipt: receipt,
          expires: Date().addingTimeInterval(55).timeIntervalSince1970, requested: nil),
        pending: true)
      var draft = DirectPairingDraft()
      draft.apply(.fullAccess, in: model.policy)
      // No suspension before cancellation, so the watcher cannot send any requests.
      model.setupWatcher.start(link, model: model, draft: draft)
      model.clearPairingRequest()
      model.activePairingRequest = scopedRequest()
      let pending = model.setupWatcher.draft
      model.setupWatcher.cancel()
      model.bindPairingDraft(try #require(pending), to: link)
      let correct = try scopedReview(model, reference: reference)
      let seeded = model.initialPairingSelection(for: correct)
      #expect(seeded.preset == .fullAccess)
      #expect(seeded.available == [.photos])
      for review in [
        try scopedReview(model),
        try scopedReview(model, reference: String(repeating: "b", count: 64)),
      ] {
        let blocked = model.initialPairingSelection(for: review)
        #expect(blocked.preset == .readOnly)
        #expect(blocked.excluded == [.photos])
      }
      #expect(model.initialPairingSelection(for: correct, at: link.expires).excluded == [.photos])
      model.clearPairingRequest()
      #expect(model.initialPairingSelection(for: correct).excluded == [.photos])
    }
  }

  @Test(arguments: [true, false])
  func consumedApprovalNeverRetriesAndReconcilesOnlyItsOwnGrant(localFailure: Bool) async throws {
    try await withModel { model in
      model.policy = try model.policyStore.update {
        $0.local = [.mail]
        $0.remote = [.mail]
      }
      let review = try scopedReview(model)
      let grant = try #require(review.request.grantId)
      model.incomingReview = review
      model.pairingSelection = PairingSelection(
        catalog: [.mail: [MCPReaderResource(id: localFailure ? "*" : "mailbox", title: "Fixture")]],
        available: [.mail])
      model.pairingNickname = "Gemini Work"
      await model.confirmAccess(review, approved: true) { _, _, _ in grant }
      #expect(model.incomingReview == nil)
      #expect(!model.pairingNeedsRetry)
      #expect(model.browserHandoff == review)
      #expect((model.browserStep?.partialMessage != nil) == localFailure)
      await model.confirmAccess(review, approved: true) { _, _, _ in
        Issue.record("Already consumed")
        return grant
      }
      func connection(_ id: String) -> CloudAuthorizedGrant {
        CloudAuthorizedGrant(
          grantId: id, clientId: review.request.clientId, clientName: "Assistant",
          deviceId: "mac", sources: [.mail], allowsPhotoPreview: false, expiresAt: .distantFuture)
      }
      model.grants = [connection(UUID().uuidString.lowercased())]
      model.reconcileBrowserHandoff()
      #expect(model.browserHandoff == review)
      model.reconcileBrowserHandoff(at: review.request.expiresAt)
      #expect(model.browserHandoff == nil)
      #expect(model.partialPairingMessage?.contains(grant.suffix(8)) == true)
      model.grants = [connection(grant)]
      #expect((model.partialPairingMessage != nil) == localFailure)
      if localFailure {
        #expect(
          model.policyStore.reload().grantRevision(for: .remote(deviceID: "mac", grantID: grant))
            == nil)
      }
    }
  }
}
