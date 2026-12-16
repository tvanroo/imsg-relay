import CryptoKit
import Foundation
import RelayCore
import RelayReadModel
import Testing

@testable import RelayMCP

private let macID = "372d870b-06c7-40a2-865f-839828a5dde5"
private let otherID = "732d870b-06c7-40a2-865f-839828a5dde5"
private let grantID = "272d870b-06c7-40a2-865f-839828a5dde5"
private let licenseID = "872d870b-06c7-40a2-865f-839828a5dde5"

private func expandedPolicy(_ version: Int = 2) -> MCPPolicySnapshot {
  var policy = MCPPolicySnapshot(
    policyVersion: version, local: [.mail, .books, .messages], remote: [.messages, .mail, .books])
  policy.localContentSources = [.mail, .books]
  policy.remoteContentSources = [.mail]
  return policy
}

@Suite("Cloud Bridge grant isolation")
struct CloudGrantTests {
  @Test("No inherited expanded access. Grant revision and device bind approvals and revocation.")
  func pendingApproval() async throws {
    let client = MockCloudBridgeClient()
    for (slot, id) in [(1, macID), (2, otherID)] {
      try await client.seedOccupiedSlot(
        slot: slot, deviceId: id, publicKey: Curve25519.Signing.PrivateKey().publicKey)
      _ = try await client.syncRemotePolicy(deviceId: id, policy: expandedPolicy())
    }
    let request = try await client.issuePairingCode(deviceId: macID)
    try await client.confirmPairing(deviceId: macID, requestId: request.requestId, approved: true)
    let grants = try await client.listGrants(deviceId: macID)
    let grant = try #require(grants.first)
    #expect(grant.pendingApproval)
    #expect(grant.sources == [.messages])
    #expect(grant.requestedSources == [.mail, .books, .messages])
    #expect(grant.contentSources.isEmpty)
    #expect(grant.requestedContentSources == [.mail])
    #expect(try await client.listGrants(deviceId: otherID).isEmpty)

    await #expect(throws: CloudBridgeError.grantNotFound) {
      try await client.revokeGrant(deviceId: otherID, grantId: grant.grantId)
    }
    await #expect(throws: CloudBridgeError.grantNotFound) {
      _ = try await client.updateGrant(
        deviceId: otherID, grantId: grant.grantId, grantRevision: 1, catalogRevision: 2,
        sources: [.mail], contentSources: [.mail])
    }
    await #expect(throws: CloudBridgeError.self) {
      _ = try await client.updateGrant(
        deviceId: macID, grantId: grant.grantId, grantRevision: 1, catalogRevision: 2,
        sources: [.books], contentSources: [.books])
    }
    let approved = try await client.updateGrant(
      deviceId: macID, grantId: grant.grantId, grantRevision: 1, catalogRevision: 2,
      sources: [.mail], contentSources: [.mail])
    #expect(!approved.pendingApproval)
    #expect(approved.grantRevision == 2)
    #expect(approved.contentSources == [.mail])
    await #expect(throws: CloudBridgeError.staleGrantRevision) {
      _ = try await client.updateGrant(
        deviceId: macID, grantId: grant.grantId, grantRevision: 1, catalogRevision: 2,
        sources: [.books], contentSources: [])
    }
    let reduced = try await client.updateGrant(
      deviceId: macID, grantId: grant.grantId, grantRevision: 2, catalogRevision: 1,
      sources: [], contentSources: [])
    #expect(reduced.sources.isEmpty && reduced.contentSources.isEmpty)
    #expect(reduced.grantRevision == 3)
    #expect(reduced.requestedSources == grant.requestedSources)
    try await client.revokeGrant(deviceId: macID, grantId: grant.grantId)
    #expect(try await client.listGrants(deviceId: macID).isEmpty)
  }

  @Test("Lowered permissions survive a later increase in the device ceiling")
  func narrowingIsDurable() async throws {
    let client = MockCloudBridgeClient()
    try await client.seedOccupiedSlot(
      slot: 1, deviceId: macID, publicKey: Curve25519.Signing.PrivateKey().publicKey)
    _ = try await client.syncRemotePolicy(deviceId: macID, policy: expandedPolicy())
    let request = try await client.issuePairingCode(deviceId: macID)
    try await client.confirmPairing(deviceId: macID, requestId: request.requestId, approved: true)
    let records = try await client.listGrants(deviceId: macID)
    let record = try #require(records.first)
    let approved = try await client.updateGrant(
      deviceId: macID, grantId: record.grantId, grantRevision: 1, catalogRevision: 2,
      sources: [.mail], contentSources: [.mail])
    var reduced = expandedPolicy(3)
    reduced.remoteContentSources = []
    _ = try await client.syncRemotePolicy(deviceId: macID, policy: reduced)
    _ = try await client.syncRemotePolicy(deviceId: macID, policy: expandedPolicy(4))
    let result = try await client.listGrants(deviceId: macID)
    let after = try #require(result.first)
    #expect(after.grantRevision == approved.grantRevision + 1)
    #expect(after.contentSources.isEmpty)
    #expect(after.sources == [.mail])
    #expect(after.requestedContentSources == [.mail])
  }

  @Test("Empty remote policy cannot supply synthetic Messages access")
  func emptyPolicy() async throws {
    let client = MockCloudBridgeClient()
    try await client.seedOccupiedSlot(
      slot: 1, deviceId: macID, publicKey: Curve25519.Signing.PrivateKey().publicKey)
    _ = try await client.syncRemotePolicy(deviceId: macID, policy: MCPPolicySnapshot())
    let request = try await client.issuePairingCode(deviceId: macID)
    try await client.confirmPairing(deviceId: macID, requestId: request.requestId, approved: true)
    let grants = try await client.listGrants(deviceId: macID)
    #expect(grants.isEmpty)
  }
}

private func grantFields() -> [String: MCPJSONValue] {
  [
    "grantId": .string(grantID), "deviceId": .string(macID),
    "clientId": .string("e39ecdf6-e682-47ea-b5ab-ddc4858a9bbc"),
    "clientName": .string("Synthetic assistant"), "status": .string("active"),
    "created": .int(1_800_000_000), "expires": .int(2_000_000_000),
    "scope": .string("mcp:read"), "pairCodeMask": .null, "revoked": .null,
    "grantRevision": .int(2), "catalogRevision": .int(2), "pendingApproval": .bool(false),
    "requestedSources": .array([.string("mail"), .string("messages")]),
    "requestedContentSources": .array([.string("mail")]),
    "sources": .array([.string("mail")]), "contentSources": .array([.string("mail")]),
  ]
}

private actor GrantHTTPFixture: CloudHTTPTransport {
  private let publicKey: Curve25519.Signing.PublicKey
  private(set) var calls = [String]()
  private var identifiers = Set<UUID>()

  init(_ publicKey: Curve25519.Signing.PublicKey) {
    self.publicKey = publicKey
  }

  func send(_ request: URLRequest) async throws -> CloudHTTPResponse {
    let method = try #require(request.httpMethod)
    let path = try #require(request.url?.path)
    let proof = try #require(request.value(forHTTPHeaderField: "Mac-Proof"))
    let claims = try DeviceIdentityStore.verifyMacProof(
      proof, publicKey: publicKey, expectedAudience: "https://api.mac-relay.com",
      expectedMethod: method, expectedPath: path, expectedBody: request.httpBody ?? Data())
    #expect(claims.iss == macID && claims.sub == licenseID)
    #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
    if method != "POST" {
      let identifier = try #require(
        UUID(uuidString: request.value(forHTTPHeaderField: "Idempotency-Key") ?? ""))
      let unique = identifiers.insert(identifier).inserted
      #expect(unique)
    }
    let body = try request.httpBody.map { try MCPJSONValue.parse($0) }
    calls.append(method)
    switch (method, path) {
    case ("PUT", "/v1/policy"):
      #expect(body?["catalogRevision"] == .int(2))
      #expect(body?["remoteContentSources"] == .array([.string("mail")]))
      #expect(body?["localContentSources"] == nil)
      return .init(statusCode: 200, body: Data(#"{"policyVersion":2,"sessionEpoch":1}"#.utf8))
    case ("POST", "/v1/tunnel"):
      if calls.filter({ $0 == "POST" }).count == 1 {
        #expect(body?["catalogRevision"] == .int(2))
        return .init(statusCode: 400)
      }
      #expect(body?["catalogRevision"] == nil)
      let reply = MCPJSONValue.object([
        "wss": .string("wss://fixture.invalid"), "expires": .int(2_000_000_000),
        "sessionEpoch": .int(1), "replyGroup": .string("fixture_0123456789abcdef"),
      ])
      return .init(statusCode: 200, body: try reply.serializedData())
    case ("PATCH", "/v1/grants/\(grantID)"):
      var expected: [String: MCPJSONValue] = [
        "catalogRevision": .int(2), "grantRevision": .int(1),
        "sources": .array([.string("mail")]), "contentSources": .array([.string("mail")]),
      ]
      if calls.filter({ $0 == "PATCH" }).count == 5 {
        expected["approveAdditionalSources"] = .bool(true)
      }
      #expect(body == .object(expected))
      var fields = grantFields()
      switch calls.filter({ $0 == "PATCH" }).count {
      case 2: fields["deviceId"] = .string(otherID)
      case 3: fields["grantRevision"] = .int(1)
      case 4: return .init(statusCode: 409)
      default: break
      }
      return .init(statusCode: 200, body: try MCPJSONValue.object(fields).serializedData())
    case ("DELETE", "/v1/grants/\(grantID)"):
      #expect(body == nil)
      return .init(statusCode: 204)
    default:
      Issue.record("Unexpected request")
      return .init(statusCode: 500)
    }
  }
}

extension CloudGrantTests {
  @Test("Authentication signs the exact consent body. Wrong-device and stale replies are rejected.")
  func wireFormat() async throws {
    let dir = try MCPTestFixtures.makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = idStore(dir)
    let transport = try GrantHTTPFixture(store.publicKey())
    let client = LiveCloudBridgeClient(
      identityStore: store,
      entitlementVerifier: EntitlementVerifier(pinnedKeysByKID: ["fixture": try store.publicKey()]),
      transport: transport, initialLicenseId: licenseID,
      now: { Date(timeIntervalSince1970: 1_800_000_100) })
    _ = try await client.syncRemotePolicy(deviceId: macID, policy: expandedPolicy())
    _ = try await client.negotiateTunnel(
      deviceId: macID, ephemeralPublicKey: Curve25519.KeyAgreement.PrivateKey().publicKey,
      policyVersion: 2)
    @Sendable func save() async throws -> CloudAuthorizedGrant {
      try await client.updateGrant(
        deviceId: macID, grantId: grantID, grantRevision: 1, catalogRevision: 2,
        sources: [.mail], contentSources: [.mail])
    }
    let approved = try await save()
    #expect(approved.grantRevision == 2)
    #expect(approved.sources == [.mail])
    for _ in 0..<2 {
      await #expect(throws: LiveCloudClientError.self) { _ = try await save() }
    }
    await #expect(throws: CloudBridgeError.staleGrantRevision) { _ = try await save() }
    _ = try await client.updateGrant(
      deviceId: macID, grantId: grantID, grantRevision: 1, catalogRevision: 2,
      sources: [.mail], contentSources: [.mail], approveAdditionalSources: true)
    try await client.revokeGrant(deviceId: macID, grantId: grantID)
    #expect(
      await transport.calls == [
        "PUT", "POST", "POST", "PATCH", "PATCH", "PATCH", "PATCH", "PATCH", "DELETE",
      ])
  }

  @Test("Legacy records imply no expansion. Grant identity stays independent of client identity.")
  func consentRecords() throws {
    var legacy = grantFields()
    for field in [
      "catalogRevision", "grantRevision", "requestedSources", "requestedContentSources",
      "pendingApproval", "contentSources",
    ] {
      legacy.removeValue(forKey: field)
    }
    #expect(throws: CloudBridgeError.self) { try CloudGrantConsent.decodeGrant(.object(legacy)) }
    legacy["grantId"] = .string("187c4bbb-5be6-45e8-a057-4b64aeaa3b87")
    legacy["sources"] = .array([.string("messages")])
    let grants = try CloudGrantConsent.decodeGrants(
      from: .object([
        "grants": .array([.object(legacy), .object(grantFields())])
      ]))
    #expect(grants.count == 2)
    #expect(grants[0].clientId == grants[1].clientId)
    #expect(grants[0].grantId != grants[1].grantId)
    #expect(grants[0].catalogRevision == 1 && grants[0].contentSources.isEmpty)
    #expect(grants[1].catalogRevision == 2 && grants[1].contentSources == [.mail])
    #expect(throws: LiveCloudClientError.self) {
      try CloudGrantConsent.decodeGrants(
        from: .object(["grants": .array([.object(legacy), .object(legacy)])]))
    }
  }

  @Test("Invalid approval records never become usable")
  func malformedApprovals() throws {
    let invalid: [(String, MCPJSONValue?)] = [
      ("sources", .array([.string("mail"), .string("mail")])),
      ("sources", .array([.string("unknown")])),
      ("requestedSources", .array([])), ("requestedContentSources", .array([])),
      ("grantRevision", nil), ("grantRevision", .int(0)), ("catalogRevision", .int(1)),
      ("catalogRevision", .int(3)), ("pendingApproval", .bool(true)),
      ("contentSources", .array([.string("messages")])), ("deviceId", .null),
    ]
    for (key, invalidValue) in invalid {
      var fields = grantFields()
      fields[key] = invalidValue
      #expect(throws: (any Error).self) { try CloudGrantConsent.decodeGrant(.object(fields)) }
    }
  }
}

private struct EntitlementFixture: CloudHTTPTransport {
  let payload: Data

  func send(_ request: URLRequest) async throws -> CloudHTTPResponse {
    #expect(request.url?.path == "/v1/entitlement")
    #expect(request.httpMethod == "POST")
    #expect(request.value(forHTTPHeaderField: "Mac-Proof") != nil)
    return CloudHTTPResponse(statusCode: 200, body: payload)
  }
}

extension CloudGrantTests {
  @Test("Only the current Mac’s active grants and pending requests reach the assistant list")
  func signedStatus() async throws {
    let dir = try MCPTestFixtures.makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = idStore(dir)
    let issuer = Curve25519.Signing.PrivateKey()
    let time: Int64 = 1_800_000_100
    let claims = EntitlementTokenClaims(
      iss: "https://api.mac-relay.com", sub: licenseID, deviceId: macID,
      cnf: .init(jkt: try store.jwkThumbprint()), epoch: 1, plan: .standardMonthly,
      state: .active, iat: time, nbf: time, exp: time + 600, jti: UUID().uuidString.lowercased())
    let token = try EntitlementVerifier.sign(claims: claims, kid: "fixture", privateKey: issuer)
    var records = [MCPJSONValue.object(grantFields())]
    for status in ["expired", "revoked", "other", "pending"] {
      var fields = grantFields()
      fields["grantId"] = .string(UUID().uuidString.lowercased())
      switch status {
      case "expired": fields["expires"] = .int(time)
      case "revoked":
        fields["revoked"] = .int(time - 1)
        fields["status"] = .string("revoked")
      case "other": fields["deviceId"] = .string(otherID)
      default:
        fields["pendingApproval"] = .bool(true)
        fields["catalogRevision"] = .int(1)
        fields["sources"] = .array([])
        fields["contentSources"] = .array([])
      }
      records.append(.object(fields))
    }
    let payload = try MCPJSONValue.object([
      "jwt": .string(token), "grants": .array(records),
    ]).serializedData()
    let client = LiveCloudBridgeClient(
      identityStore: store,
      entitlementVerifier: EntitlementVerifier(pinnedKeysByKID: ["fixture": issuer.publicKey]),
      transport: EntitlementFixture(payload: payload), initialLicenseId: licenseID,
      now: { Date(timeIntervalSince1970: Double(time)) })
    let grants = try await client.listGrants(deviceId: macID)
    try #require(grants.count == 2)
    #expect(grants[0].clientId == grants[1].clientId)
    #expect(grants[0].grantId == grantID)
    #expect(grants[1].pendingApproval)
    #expect(grants[1].requestedContentSources == [.mail])
    #expect(grants[1].sources.isEmpty)
  }

  @Test(
    "Sending the legacy policy keeps the old wire shape. Expanded content must fit both ceilings.")
  func devicePolicy() throws {
    let legacy = MCPPolicySnapshot(policyVersion: 1, local: [.messages], remote: [.messages])
    let body = try CloudDevicePolicy(legacy).requestBody
    #expect(Set(body.keys) == ["policyVersion", "local", "remote", "preview", "gmail"])
    var denied = expandedPolicy()
    denied.remoteContentSources = [.messages]
    #expect(throws: CloudBridgeError.self) { try CloudDevicePolicy(denied) }
    denied.remoteContentSources = [.mail]
    denied.localContentSources = []
    #expect(throws: CloudBridgeError.self) { try CloudDevicePolicy(denied) }
  }
}

extension CloudGrantTests {
  @Test("Only explicit additions to one approved connection can use newly available sources")
  func explicitAdditionalApproval() async throws {
    let client = MockCloudBridgeClient()
    try await client.seedOccupiedSlot(
      slot: 1, deviceId: macID, publicKey: Curve25519.Signing.PrivateKey().publicKey)
    let legacy = MCPPolicySnapshot(policyVersion: 2, local: [.messages], remote: [.messages])
    _ = try await client.syncRemotePolicy(deviceId: macID, policy: legacy)
    for _ in 0..<2 {
      let pairing = try await client.issuePairingCode(deviceId: macID)
      try await client.confirmPairing(deviceId: macID, requestId: pairing.requestId, approved: true)
    }
    let before = try await client.listGrants(deviceId: macID)
    let first = try #require(before.first)
    let second = try #require(before.last)
    #expect(first.grantId != second.grantId)
    _ = try await client.syncRemotePolicy(deviceId: macID, policy: expandedPolicy(3))
    await #expect(throws: CloudBridgeError.self) {
      _ = try await client.updateGrant(
        deviceId: macID, grantId: first.grantId, grantRevision: 1, catalogRevision: 2,
        sources: [.mail], contentSources: [.mail])
    }
    await #expect(throws: CloudBridgeError.self) {
      _ = try await client.updateGrant(
        deviceId: macID, grantId: first.grantId, grantRevision: 1, catalogRevision: 2,
        sources: [.books], contentSources: [.books], approveAdditionalSources: true)
    }
    let after = try await client.updateGrant(
      deviceId: macID, grantId: first.grantId, grantRevision: 1, catalogRevision: 2,
      sources: [.mail], contentSources: [.mail], approveAdditionalSources: true)
    #expect(after.sources == [.mail])
    #expect(after.requestedSources == [.messages, .mail])
    #expect(after.contentSources == [.mail])
    #expect(!after.allowsPhotoPreview)
    #expect(try await client.listGrants(deviceId: macID).contains(second))
  }
}
