import CryptoKit
import Foundation
import RelayCore
import RelayReadModel
import Testing

@testable import RelayMCP

struct TrialCredentialTests {
  @Test func trialDisconnectSignsAnEmptyDeleteEvenWithAManagementSession() async throws {
    let dir = try tempDir("trial-stop")
    defer { try? FileManager.default.removeItem(at: dir) }
    let now = Date(timeIntervalSince1970: 1_770_000_000)
    let store = idStore(dir, now: { now })
    let pub = try store.publicKey()
    let issuer = Curve25519.Signing.PrivateKey()
    let verifier = EntitlementVerifier(
      pinnedKeysByKID: ["ent-k1": issuer.publicKey], expectedIssuer: "https://api.mac-relay.com")
    let jwt = try signEnt(issuer, pub: pub, now: now)
    try store.updateSnapshot {
      $0.deviceId = testDevId
      $0.selectedSlot = 1
      $0.trialExpiresAtEpoch = 1_770_000_120
      $0.trialEndPending = true
      $0.cachedEntitlementJWT = jwt
    }
    let transport = MockTransport { req in
      #expect(req.httpMethod == "DELETE")
      #expect(req.url?.path == "/v1/devices/\(testDevId)")
      #expect(req.httpBody == nil)
      #expect(req.value(forHTTPHeaderField: "Cookie") == nil)
      #expect(req.value(forHTTPHeaderField: "X-CSRF-Token") == nil)
      #expect(UUID(uuidString: req.value(forHTTPHeaderField: "Idempotency-Key") ?? "") != nil)
      let proof = try #require(req.value(forHTTPHeaderField: "Mac-Proof"))
      let verified = try DeviceIdentityStore.verifyMacProof(
        proof, publicKey: pub, expectedAudience: "https://api.mac-relay.com",
        expectedMethod: "DELETE", expectedPath: "/v1/devices/\(testDevId)", expectedBody: Data(),
        now: now)
      #expect(verified.sub == testLicId)
      return CloudHTTPResponse(statusCode: 204, body: Data())
    }
    let client = LiveCloudBridgeClient(
      identityStore: store, entitlementVerifier: verifier, transport: transport,
      managementSession: CloudManagementSession(
        cookieValue: "fixture", csrfToken: "fixture", siteOrigin: "https://mac-relay.com"),
      now: { now })
    try await client.unbindSlot(deviceId: testDevId, targetDeviceId: testDevId)
    #expect(store.snapshot().selectedSlot == nil)
    #expect(store.snapshot().cachedEntitlementJWT == nil)
  }

  @Test(arguments: [true, false])
  func delayedEntitlementCannotRestoreTrialOrReplacePaidLicense(status: Bool) async throws {
    let dir = try tempDir("trial-late")
    defer { try? FileManager.default.removeItem(at: dir) }
    let now = Date(timeIntervalSince1970: 1_770_000_000)
    let store = idStore(dir, now: { now })
    let issuer = Curve25519.Signing.PrivateKey()
    let verifier = EntitlementVerifier(
      pinnedKeysByKID: ["ent-k1": issuer.publicKey], expectedIssuer: "https://api.mac-relay.com")
    let jwt = try signEnt(issuer, pub: store.publicKey(), now: now)
    try store.updateSnapshot {
      $0.deviceId = testDevId
      $0.selectedSlot = 1
      $0.trialExpiresAtEpoch = 1_770_000_120
      $0.cachedEntitlementJWT = jwt
    }
    let transport = MockTransport { req in
      #expect(req.url?.path == "/v1/entitlement")
      try store.updateSnapshot {
        $0.trialExpiresAtEpoch = nil
        $0.selectedSlot = status ? nil : 2
        $0.cachedEntitlementJWT = status ? nil : "new-binding"
      }
      return CloudHTTPResponse(statusCode: 200, body: Data(#"{"jwt":"\#(jwt)"}"#.utf8))
    }
    let client = LiveCloudBridgeClient(
      identityStore: store, entitlementVerifier: verifier, transport: transport, now: { now })
    do {
      if status {
        _ = try await client.fetchStatus(deviceId: testDevId)
      } else {
        _ = try await client.refreshEntitlement(deviceId: testDevId)
      }
      Issue.record("A response from the previous binding was accepted.")
    } catch is CancellationError {}
    let saved = store.reloadSnapshot()
    #expect(saved.trialExpiresAtEpoch == nil)
    let correctBinding = saved.cachedEntitlementJWT == (status ? nil : "new-binding")
    #expect(correctBinding)
  }
}
