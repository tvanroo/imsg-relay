import CryptoKit
import Foundation
import RelayCore
import RelayReadModel
import Testing

@testable import RelayMCP

@Suite("Cloud Deep Link & Mock Bridge Client")
struct CloudBridgeTests {
  @Test("Deep-link parser enforces strict URL shape and rejects durable MRLY codes")
  func deepLinkValidation() throws {
    let validURL = try #require(URL(string: "mac-relay://activate?code=act_single_use_123"))
    #expect(CloudDeepLinkParser.parse(validURL) == .success("act_single_use_123"))

    let rejectedCases: [(String, CloudDeepLinkError)] = [
      ("https://activate?code=abc", .invalidScheme), ("mac-relay://manage?code=abc", .invalidHost),
      ("mac-relay://activate/extra?code=abc", .unexpectedPath),
      ("mac-relay://activate?code=abc#frag", .fragmentNotAllowed),
      ("mac-relay://activate?code=abc&extra=1", .invalidQueryParameters),
      ("mac-relay://activate?code=", .emptyCode),
      ("mac-relay://activate?code=abc%20def", .illegalCharacters),
      ("mac-relay://activate?code=MRLY-ABCD-EFGH-JKMN-PQRS", .durableCodeNotAllowed),
      ("mac-relay://activate?code=mrly0000000000000000", .durableCodeNotAllowed),
      ("mac-relay://activate?code=\(String(repeating: "a", count: 257))", .codeTooLong(257)),
    ]
    for (rawURL, expectedError) in rejectedCases {
      #expect(
        CloudDeepLinkParser.parse(try #require(URL(string: rawURL))) == .failure(expectedError))
    }
  }

  @Test("MockCloudBridgeClient handles slots, pairing, grants, and monotonic subset policy sync")
  func mockBridgeFlows() async throws {
    let code = try CrockfordLicenseCode(parsing: "MRLY-ABCD-EFGH-JKMN-9XYZ")
    let client = MockCloudBridgeClient(validCodes: [code], validTickets: ["act_1"])
    let (k1, k2, k3, k4) = (
      Curve25519.Signing.PrivateKey(), Curve25519.Signing.PrivateKey(),
      Curve25519.Signing.PrivateKey(), Curve25519.Signing.PrivateKey()
    )
    let activation = try await client.activate(
      licenseCode: code, slot: nil, deviceId: "dev-1", publicKey: k1.publicKey)
    #expect(activation.slot == 1 && activation.maskedCode == code.masked)

    let verifier = EntitlementVerifier(pinnedKeysByKID: ["mock-k1": client.issuerPublicKey])
    let verified = try verifier.verify(
      try #require(activation.status.entitlementJWT),
      expectedThumbprint: Ed25519JWK(publicKey: k1.publicKey).jktThumbprint,
      expectedDeviceId: "dev-1"
    )
    #expect(verified.isEntitled)

    _ = try await client.activate(
      ticket: "act_1", slot: nil, deviceId: "dev-2", publicKey: k2.publicKey)
    await #expect(throws: CloudBridgeError.invalidTicket) {
      _ = try await client.activate(
        ticket: "act_1", slot: nil, deviceId: "dev-3", publicKey: k3.publicKey)
    }

    _ = try await client.activate(
      licenseCode: code, slot: nil, deviceId: "dev-3", publicKey: k3.publicKey)
    await #expect(throws: CloudBridgeError.seatLimitReached) {
      _ = try await client.activate(
        licenseCode: code, slot: nil, deviceId: "dev-4", publicKey: k4.publicKey)
    }
    try await client.unbindSlot(deviceId: "dev-1", targetDeviceId: "dev-3")
    #expect(
      try await client.activate(
        licenseCode: code, slot: nil, deviceId: "dev-4", publicKey: k4.publicKey
      ).slot == 3)

    let validPolicy = MCPPolicySnapshot(policyVersion: 2, local: [.messages], remote: [.messages])
    #expect(try await client.syncRemotePolicy(deviceId: "dev-1", policy: validPolicy) == 2)
    let pairing = try await client.issuePairingCode(deviceId: "dev-1")
    #expect(pairing.pairCode.count == 6)
    try await client.confirmPairing(deviceId: "dev-1", requestId: pairing.requestId, approved: true)
    let grants = try await client.listGrants(deviceId: "dev-1")
    #expect(grants.count == 1)
    try await client.revokeGrant(deviceId: "dev-1", grantId: grants[0].grantId)
    #expect(try await client.listGrants(deviceId: "dev-1").isEmpty)

    let denied = try await client.issuePairingCode(deviceId: "dev-1")
    try await client.confirmPairing(deviceId: "dev-1", requestId: denied.requestId, approved: false)
    #expect(try await client.listGrants(deviceId: "dev-1").isEmpty)

    await client.seedTicket("act_challenge")
    let chg = try await client.requestActivationChallenge(
      ticket: "act_challenge", deviceId: "dev-5", publicKey: k3.publicKey)
    await #expect(throws: CloudBridgeError.matchCodeMismatch) {
      _ = try await client.confirmActivationChallenge(
        challengeId: chg.challengeId, matchCode: "000000", slot: nil)
    }

    // Replaying identical state after a lost acknowledgment must not change the session.
    #expect(try await client.syncRemotePolicy(deviceId: "dev-1", policy: validPolicy) == 2)
    let conflict = MCPPolicySnapshot(policyVersion: 2, local: [.messages], remote: [])
    await #expect(throws: CloudBridgeError.stalePolicyVersion(expectedGreaterThan: 2, got: 2)) {
      _ = try await client.syncRemotePolicy(deviceId: "dev-1", policy: conflict)
    }
    var invalidSubset = MCPPolicySnapshot(policyVersion: 3, local: [.messages], remote: [.messages])
    invalidSubset.remote.insert(.photos)
    await #expect(
      throws: CloudBridgeError.invalidPolicy("remote sources must be a subset of local sources.")
    ) {
      _ = try await client.syncRemotePolicy(deviceId: "dev-1", policy: invalidSubset)
    }
  }
}
