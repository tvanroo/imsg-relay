import CryptoKit
import Foundation
import IMsgRelayCore
import RelayCore
import RelayReadModel
import Testing

@testable import RelayMCP

private final class EphemeralKeychainBackend: KeychainBackend, @unchecked Sendable {
  private let lock = NSLock()
  private var items: [String: Data] = [:]

  func copyMatching(
    service: String, account: String, returnType: KeychainReturnType
  ) -> (status: Int32, data: Data?) {
    lock.withLock {
      guard let data = items["\(service):\(account)"] else {
        return (KeychainStatus.itemNotFound, nil)
      }
      return (KeychainStatus.success, returnType == .data ? data : nil)
    }
  }

  func add(service: String, account: String, data: Data) -> Int32 {
    update(service: service, account: account, data: data)
  }

  func update(service: String, account: String, data: Data) -> Int32 {
    lock.withLock { items["\(service):\(account)"] = data }
    return KeychainStatus.success
  }

  func delete(service: String, account: String) -> Int32 {
    lock.withLock {
      items.removeValue(forKey: "\(service):\(account)") == nil
        ? KeychainStatus.itemNotFound : KeychainStatus.success
    }
  }
}

@Suite("Cloud Pinned Trust Keys & Live Staging Pinning")
struct CloudPinnedTrustTests {
  @Test("Staging and production pinned key sets are distinct and non-empty")
  func pinnedPublicKeySets() {
    let stgKeys = CloudPinnedTrustDefaults.entitlementPublicKeys(for: .staging)
    let prodKeys = CloudPinnedTrustDefaults.entitlementPublicKeys(for: .production)
    let stgGw = CloudPinnedTrustDefaults.gatewayPublicKey(for: .staging)
    let prodGw = CloudPinnedTrustDefaults.gatewayPublicKey(for: .production)

    #expect(stgKeys[CloudPinnedTrustDefaults.stagingEntitlementKID] != nil)
    #expect(prodKeys[CloudPinnedTrustDefaults.productionEntitlementKID] != nil)
    #expect(
      stgKeys[CloudPinnedTrustDefaults.stagingEntitlementKID]?.rawRepresentation
        != prodKeys[CloudPinnedTrustDefaults.productionEntitlementKID]?.rawRepresentation
    )
    #expect(stgGw.rawRepresentation != prodGw.rawRepresentation)
  }

  @Test(
    "Live Staging client binds, verifies pinned ent-v1 JWT, connects Web PubSub WSS, and unbinds")
  func liveStagingPinningRoundTrip() async throws {
    guard let rawCode = ProcessInfo.processInfo.environment["MACRELAY_LIVE_STAGING_LICENSE_CODE"],
      !rawCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else {
      // Skipped during offline CI; exercised live against staging-api.mac-relay.com during Wave 6C.
      return
    }

    let tmpDir = try MCPTestFixtures.makeTempDir()
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let stageURL = URL(string: "https://staging-api.mac-relay.com")!
    let identityStore = DeviceIdentityStore(
      stateFileURL: tmpDir.appendingPathComponent("cloud-state.json"),
      backend: EphemeralKeychainBackend()
    )
    let verifier = EntitlementVerifier(
      pinnedKeysByKID: CloudPinnedTrustDefaults.entitlementPublicKeys(for: .staging),
      expectedIssuer: stageURL.absoluteString
    )
    let gwKey = CloudPinnedTrustDefaults.gatewayPublicKey(for: .staging)
    let client = LiveCloudBridgeClient(
      baseURL: stageURL,
      identityStore: identityStore,
      entitlementVerifier: verifier,
      gatewayPublicKey: gwKey
    )

    let deviceId = UUID().uuidString.lowercased()
    let pubKey = try identityStore.publicKey()
    let code = try CrockfordLicenseCode(parsing: rawCode)

    let activated = try await client.activate(
      licenseCode: code,
      slot: nil,
      deviceId: deviceId,
      publicKey: pubKey
    )
    #expect((1...3).contains(activated.slot))

    let refreshed = try await client.refreshEntitlement(deviceId: deviceId)
    #expect(refreshed.isEntitled)

    // Cross-environment production verifier must reject staging JWT with invalidSignature
    let prodVerifier = EntitlementVerifier(
      pinnedKeysByKID: CloudPinnedTrustDefaults.entitlementPublicKeys(for: .production),
      expectedIssuer: stageURL.absoluteString
    )
    if let jwt = identityStore.snapshot().cachedEntitlementJWT {
      #expect(throws: EntitlementVerificationError.invalidSignature) {
        try prodVerifier.verify(
          jwt,
          expectedThumbprint: identityStore.jwkThumbprint(),
          expectedDeviceId: deviceId
        )
      }
    }

    // Real Web PubSub WSS connection & presence heartbeat using pinned gateway key
    let fixture = try MCPTestFixtures.makeFixtureEnvironment(
      sources: [.messages],
      previewAllowed: false
    )
    defer { try? FileManager.default.removeItem(at: fixture.dir) }
    let policy = try fixture.policyStore.setRemoteSources([.messages])
    let ver = try await client.syncRemotePolicy(deviceId: deviceId, policy: policy)
    let tunnelCfg = CloudTunnelConfiguration(
      deviceId: deviceId,
      initialPolicyVersion: ver,
      heartbeatInterval: .seconds(2),
      pinnedGatewayPublicKey: gwKey
    )
    let tunnel = try CloudTunnelClient(
      configuration: tunnelCfg,
      negotiator: client,
      identityStore: identityStore,
      mcpServer: fixture.server
    )
    await tunnel.start()
    var connected = false
    for _ in 0..<50 {
      let currentState = await tunnel.state
      if currentState == CloudTunnelConnectionState.connected {
        connected = true
        break
      }
      try await Task.sleep(for: .milliseconds(100))
    }
    #expect(connected)
    // Wait past one 2s heartbeat cycle to verify zero Web PubSub "type: ping" disconnects
    try await Task.sleep(for: .seconds(3))
    let finalState = await tunnel.state
    #expect(finalState == CloudTunnelConnectionState.connected)
    await tunnel.stop()

    try await client.unbindSlot(deviceId: deviceId, targetDeviceId: deviceId)
  }
}
