import Foundation
import RelayCore
import RelayMCP
import RelayReadModel
import Testing

@testable import IMsgRelayApp

@MainActor
struct CloudTrialEndTests {
  private func fixture(_ run: (RelayMCPViewModel) async throws -> Void) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let policy = MCPPolicyStore(fileURL: root.appendingPathComponent("policy.json"))
    try policy.update {
      $0.local = [.messages, .photos, .mail]
      $0.remote = $0.local
      $0.localContentSources = [.mail]
      $0.remoteContentSources = [.mail]
    }
    try policy.setPhotoPreviewAllowed(true)
    let identity = DeviceIdentityStore(stateFileURL: root.appendingPathComponent("identity.json"))
    let model = RelayMCPViewModel(
      policyStore: policy,
      receiptStore: HarnessReceiptStore(fileURL: root.appendingPathComponent("receipts.json")),
      identityStore: identity, cloudClient: MockCloudBridgeClient(),
      tccChecker: StaticTCCAuthorizationChecker())
    defer { model.trialExpiryTask?.cancel() }
    model.cloudState = try identity.updateSnapshot {
      $0.deviceId = "mac"
      $0.selectedSlot = 1
      $0.cloudBridgeEnabled = true
      $0.trialExpiresAtEpoch = Int64(Date().timeIntervalSince1970) + 120
    }
    try await run(model)
  }

  @Test func permissionChangesClearOnlyTheUnusedPrompt() async throws {
    try await fixture { model in
      func pending(_ id: String = "") -> CloudPairingRequest {
        CloudPairingRequest(
          requestId: id, pairCode: "synthetic", clientId: "", origin: "",
          requestedSources: [], requestsPhotoPreview: false,
          expiresAt: Date().addingTimeInterval(60))
      }
      model.activePairingRequest = pending()
      model.pairingSecondsRemaining = 60
      model.policy.local.insert(.notes)
      #expect(model.activePairingRequest != nil)
      model.policy.remoteContentSources.remove(.mail)
      #expect(model.activePairingRequest == nil && model.pairingSecondsRemaining == 0)
      model.activePairingRequest = pending()
      model.policy.remote.remove(.messages)
      #expect(model.activePairingRequest == nil)
      model.activePairingRequest = pending()
      model.policy.setRemotePreviewAllowed(false)
      #expect(model.activePairingRequest == nil)
      model.activePairingRequest = pending("browser")
      model.policy.remote.insert(.messages)
      #expect(model.activePairingRequest?.requestId == "browser")
      model.cloudAccessSync = .sending
      let code = await model.issuePairingCode()
      #expect(code == nil && model.activePairingRequest?.requestId == "browser")
    }
  }

  @Test func unsuccessfulEndStopsLocalReadsAndDoesNotClaimRemoteSuccess() async throws {
    try await fixture { model in
      // The isolated mock has no binding and refuses the disconnect.
      await model.endCloudTrial(expired: false)
      #expect(!model.cloudState.cloudBridgeEnabled)
      #expect(model.activeTrialExpiresAt != nil)
      #expect(model.cloudStatusMessage == nil)
      #expect(model.policy.remote.isEmpty)
      #expect(model.policy.remoteContentSources.isEmpty)
      #expect(!model.policy.photoPreviewAllowed)
      #expect(model.policy.local == [.messages, .photos, .mail])
      #expect(model.policy.localContentSources == [.mail])
    }
  }

  @Test func staleEndDoesNotDisconnectPaidAccount() async throws {
    try await fixture { model in
      model.cloudState = try model.identityStore.updateSnapshot { $0.trialExpiresAtEpoch = nil }
      await model.endCloudTrial(expired: false)
      #expect(model.cloudState.cloudBridgeEnabled)
      #expect(model.cloudState.selectedSlot == 1)
      #expect(model.policy.remote.contains(.messages))
    }
  }

  @Test func failedEndStaysOffAcrossRelaunchAndCanRetry() async throws {
    try await fixture { model in
      await model.endCloudTrial(expired: false)
      #expect(model.trialEndIssue != nil)
      #expect(!model.shouldRunCloudTunnel)
      let identity = DeviceIdentityStore(stateFileURL: model.identityStore.stateFileURL)
      let client = MockCloudBridgeClient()
      try await client.seedOccupiedSlot(slot: 1, deviceId: "mac", publicKey: client.issuerPublicKey)
      let restarted = RelayMCPViewModel(
        policyStore: MCPPolicyStore(fileURL: model.policyStore.fileURL),
        receiptStore: model.receiptStore, identityStore: identity,
        cloudClient: client, tccChecker: StaticTCCAuthorizationChecker())
      #expect(restarted.trialShutdownRequired)
      #expect(restarted.policy.remote.isEmpty)
      restarted.setCloudBridgeEnabled(true)
      restarted.setRemoteSource(.messages, enabled: true)
      restarted.setLimit(.full, source: .mail, remote: true)
      #expect(!restarted.cloudState.cloudBridgeEnabled)
      #expect(restarted.policy.remote.isEmpty)
      let code = await restarted.issuePairingCode()
      #expect(code == nil)
      await restarted.refreshCloudStatus()
      #expect(!restarted.trialShutdownRequired)
      #expect(restarted.activeTrialExpiresAt == nil)
      #expect(restarted.trialEndIssue == nil)
      #expect(restarted.cloudStatusMessage != nil)
      #expect(!identity.reloadSnapshot().trialEndPending)
      #expect(identity.snapshot().selectedSlot == nil)
      let stillBound = try? await client.fetchStatus(deviceId: "mac")
      #expect(stillBound == nil)
    }
  }

  @Test func watchdogFinishesAnExpiredTrialWithoutServerAccess() async throws {
    try await fixture { model in
      await model.endCloudTrial(expired: true)
      #expect(model.cloudState.cloudBridgeEnabled)
      model.cloudState = try model.identityStore.updateSnapshot {
        $0.trialExpiresAtEpoch = Int64(Date().timeIntervalSince1970) - 1
      }
      #expect(model.trialShutdownRequired)
      model.scheduleTrialExpiryWatchdog()
      await model.trialExpiryTask?.value
      #expect(model.activeTrialExpiresAt == nil)
      #expect(model.cloudStatusMessage != nil)
      #expect(!model.trialShutdownRequired)
      #expect(!model.identityStore.reloadSnapshot().cloudBridgeEnabled)
      #expect(model.policyStore.reload().remote.isEmpty)
      #expect(!model.policy.photoPreviewAllowed)
    }
  }

  @Test func localSaveFailureRequiresRetryBeforeFinishing() async throws {
    try await fixture { model in
      let path = model.identityStore.stateFileURL
      let saved = path.appendingPathExtension("saved")
      try FileManager.default.moveItem(at: path, to: saved)
      try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
      await model.endCloudTrial(expired: false)
      #expect(model.trialEndIssue?.contains("file access") == true)
      #expect(model.cloudStatusMessage == nil)
      #expect(model.policyStore.reload().remote.isEmpty)
      #expect(model.trialShutdownRequired)
      try FileManager.default.removeItem(at: path)
      try FileManager.default.moveItem(at: saved, to: path)
      let client = try #require(model.cloudClient as? MockCloudBridgeClient)
      try await client.seedOccupiedSlot(slot: 1, deviceId: "mac", publicKey: client.issuerPublicKey)
      await model.endCloudTrial(expired: false)
      #expect(!model.trialShutdownRequired)
      #expect(model.cloudStatusMessage != nil)
      #expect(model.identityStore.reloadSnapshot().selectedSlot == nil)
    }
  }

  @Test func missingBindingCannotConfirmAnEarlyStop() async throws {
    try await fixture { model in
      model.cloudState = try model.identityStore.updateSnapshot { $0.selectedSlot = nil }
      await model.endCloudTrial(expired: false)
      #expect(model.trialEndIssue != nil)
      #expect(model.cloudStatusMessage == nil)
      #expect(model.identityStore.reloadSnapshot().trialEndPending)
      #expect(!model.cloudState.cloudBridgeEnabled)
    }
  }
}
