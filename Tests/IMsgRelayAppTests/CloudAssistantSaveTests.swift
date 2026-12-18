import CryptoKit
import Foundation
import RelayCore
import RelayMCP
import RelayReadModel
import Testing

@testable import IMsgRelayApp

struct SyntheticDeviceKey: KeychainBackend {
  let key = Curve25519.Signing.PrivateKey()
  func copyMatching(service: String, account: String, returnType: KeychainReturnType)
    -> (status: Int32, data: Data?)
  {
    (KeychainStatus.success, returnType == .data ? key.rawRepresentation : nil)
  }
  func add(service: String, account: String, data: Data) -> Int32 { KeychainStatus.authFailed }
  func update(service: String, account: String, data: Data) -> Int32 { KeychainStatus.authFailed }
  func delete(service: String, account: String) -> Int32 { KeychainStatus.authFailed }
}

@MainActor
struct CloudAssistantSaveTests {
  @Test func saveUpdatesOneExistingConnectionAndNeverRestoresUnconfirmedReads() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let key = SyntheticDeviceKey()
    let device = UUID().uuidString.lowercased()
    let identity = DeviceIdentityStore(
      stateFileURL: root.appendingPathComponent("cloud.json"), backend: key)
    try identity.updateSnapshot {
      $0.deviceId = device
      $0.selectedSlot = 1
      $0.entitlementState = .active
    }
    let policy = MCPPolicyStore(fileURL: root.appendingPathComponent("permissions.json"))
    let initial = try policy.update {
      $0.local = [.messages]
      $0.remote = [.messages]
    }
    let client = MockCloudBridgeClient()
    try await client.seedOccupiedSlot(slot: 1, deviceId: device, publicKey: key.key.publicKey)
    _ = try await client.syncRemotePolicy(deviceId: device, policy: initial)
    let pairing = try await client.issuePairingCode(deviceId: device)
    try await client.confirmPairing(deviceId: device, requestId: pairing.requestId, approved: true)
    let model = RelayMCPViewModel(
      policyStore: policy,
      receiptStore: HarnessReceiptStore(fileURL: root.appendingPathComponent("receipts.json")),
      identityStore: identity, cloudClient: client, tccChecker: StaticTCCAuthorizationChecker())
    model.entitlementVerifier = EntitlementVerifier(
      pinnedKeysByKID: ["mock-k1": client.issuerPublicKey],
      expectedIssuer: "https://api.mac-relay.com")
    await model.refreshCloudStatus()
    let firstStatus = try #require(model.remoteStatus)
    // Reopen an old snapshot whose counter came from the tunnel instead of the signed license.
    model.remoteStatus = nil
    model.cloudState.serverEpoch = firstStatus.serverEpoch + 30
    let priorToken = model.cloudState.cachedEntitlementJWT
    model.cloudState.cachedEntitlementJWT = nil
    #expect(!model.acceptsLicenseEpoch(firstStatus))
    model.cloudState.cachedEntitlementJWT = priorToken
    #expect(model.acceptsLicenseEpoch(firstStatus))
    await model.refreshCloudStatus()
    #expect(model.cloudState.serverEpoch == firstStatus.serverEpoch)
    let original = try #require(model.grants.first)
    var draft = AssistantDraft(grant: original, policy: initial)
    draft.set(.full, for: .mail)
    draft.selections[.mail]?.resourceIDs = ["inbox"]
    // Deliver a pre-save snapshot after the write has already committed.
    let appliedOldStatus = await model.refreshCloudStatus { _ in
      guard case .saved = await model.saveRemote(draft, grant: original, original: initial) else {
        Issue.record("Could not save the expanded connection")
        return firstStatus
      }
      return firstStatus
    }
    #expect(!appliedOldStatus)
    let updated = try #require(model.grants.first)
    #expect(updated.grantRevision == original.grantRevision + 1)
    #expect(model.cloudAccessSync == .idle)
    #expect(model.effectiveCloudSources(for: updated) == [.messages, .mail])
    #expect(
      policy.reload().effectiveSelection(for: updated.caller, source: .mail)?.resourceIDs == [
        "inbox"
      ])

    // Simulate a write rejection while reducing permissions. Keep the draft for a second save.
    await client.setEntitlementState(.paused)
    draft.set(.search, for: .mail)
    guard
      case .retry(let suspended, _) = await model.saveRemote(
        draft, grant: updated, original: model.policy)
    else {
      Issue.record("Expected a retryable draft")
      return
    }
    #expect(policy.reload().effectiveSelection(for: updated.caller, source: .mail) == nil)
    #expect(model.cloudErrorMessage == nil)
    await client.setEntitlementState(.active)
    guard case .saved = await model.saveRemote(draft, grant: updated, original: suspended) else {
      Issue.record("Could not retry from the same draft")
      return
    }
    let final = try #require(model.grants.first)
    #expect(final.contentSources.isEmpty)
    #expect(
      policy.reload().effectiveSelection(for: final.caller, source: .mail)?.canReadContent == false)
    #expect(policy.reload().effectiveSelection(for: updated.caller, source: .mail) == nil)
  }
}
