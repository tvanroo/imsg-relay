import CryptoKit
import Foundation
import RelayReadModel
import Testing

@testable import RelayMCP

@Suite("Direct pairing permissions")
struct CloudDirectAccessTests {
  @Test("The device signs and verifies exactly the initial direct reads, including none")
  func signedPairing() async throws {
    let dir = try tempDir("scoped-pair")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = idStore(dir)
    let pub = try store.publicKey()
    for access in [
      CloudDirectAccess(sources: [], preview: false),
      CloudDirectAccess(sources: [.voiceMemos, .messages, .photos], preview: true),
      CloudDirectAccess(sources: [.immich], preview: false),
    ] {
      let client: any CloudBridgeClientProtocol = LiveCloudBridgeClient(
        identityStore: store, entitlementVerifier: EntitlementVerifier(pinnedKeysByKID: [:]),
        transport: MockTransport { request in
          #expect(request.httpMethod == "POST")
          #expect(request.url?.path == "/v1/pair")
          #expect(request.value(forHTTPHeaderField: "Idempotency-Key") != nil)
          let body = try #require(request.httpBody)
          let proof = try #require(request.value(forHTTPHeaderField: "Mac-Proof"))
          _ = try DeviceIdentityStore.verifyMacProof(
            proof, publicKey: pub, expectedAudience: "https://api.mac-relay.com",
            expectedMethod: "POST", expectedPath: "/v1/pair", expectedBody: body)
          let scope = MCPJSONValue.object([
            "sources": .array(access.sources.map(\.rawValue).sorted().map(MCPJSONValue.string)),
            "preview": .bool(access.preview),
          ])
          #expect(try MCPJSONValue.parse(body) == .object(["directAccess": scope]))
          let response = MCPJSONValue.object([
            "directAccess": scope, "pairCode": .string("m0ck-abcd-2345"),
            "expires": .int(2_000_000_000),
          ])
          return .init(statusCode: 201, body: try JSONEncoder().encode(response))
        }, initialLicenseId: testLicId)
      let pairing = try await client.issuePairingCode(deviceId: testDevId, directAccess: access)
      #expect(pairing.requestedSources == access.sources)
      #expect(pairing.requestsPhotoPreview == access.preview)
    }
  }

  @Test("No unscoped retry when the service omits or changes the selected permissions")
  func noFallback() async throws {
    let dir = try tempDir("pair-confirm")
    defer { try? FileManager.default.removeItem(at: dir) }
    let deliveries = LockBox(0)
    let reply = LockBox(Data())
    let client = LiveCloudBridgeClient(
      identityStore: idStore(dir), entitlementVerifier: EntitlementVerifier(pinnedKeysByKID: [:]),
      transport: MockTransport { _ in
        deliveries.update { $0 += 1 }
        return .init(statusCode: 201, body: reply.get())
      }, initialLicenseId: testLicId)
    for invalid in [
      CloudDirectAccess(sources: [.mail], preview: false),
      CloudDirectAccess(sources: [.notes], preview: true),
      CloudDirectAccess(sources: [], preview: true),
    ] {
      await #expect(throws: CloudBridgeError.self) {
        _ = try await client.issuePairingCode(deviceId: testDevId, directAccess: invalid)
      }
    }
    #expect(deliveries.get() == 0)
    let access = CloudDirectAccess(sources: [.photos], preview: false)
    let malformed = [
      "",
      #","directAccess":null"#,
      #","directAccess":{"sources":[],"preview":false}"#,
      #","directAccess":{"sources":["photos","photos"],"preview":false}"#,
      #","directAccess":{"sources":["photos","mail"],"preview":false}"#,
      #","directAccess":{"sources":["photos","notes"],"preview":false}"#,
      #","directAccess":{"sources":["photos"],"preview":true}"#,
      #","directAccess":{"sources":["photos"],"preview":0}"#,
      #","directAccess":{"sources":["photos"],"preview":true,"preview":false}"#,
      #","directAccess":{"sources":["photos"],"preview":false,"write":true}"#,
    ]
    let valid = #","directAccess":{"sources":["photos"],"preview":false}"#
    let cases =
      malformed.map { ("m1ck-abcd-2345", $0) }
      + [("mock-abcd-2345", valid), ("123456", valid), ("m1ck-abcd-2!45", valid)]
    for (code, suffix) in cases {
      let json = #"{"pairCode":"\#(code)","expires":2000000000\#(suffix)}"#
      reply.update { $0 = Data(json.utf8) }
      await #expect(throws: LiveCloudClientError.self) {
        _ = try await client.issuePairingCode(deviceId: testDevId, directAccess: access)
      }
    }
    #expect(deliveries.get() == cases.count)
  }

  @Test("A connected grant with no reads is editable and has no pending requests")
  func emptyGrant() async throws {
    let row: MCPJSONValue = .object([
      "grantId": .string(testLicId), "clientId": .string(testLicId), "deviceId": .string(testDevId),
      "clientName": .string("Synthetic client"), "scope": .string("mcp:read"),
      "expires": .int(2_000_000_000), "grantRevision": .int(1), "catalogRevision": .int(1),
      "status": .string("active"), "pendingApproval": .bool(false),
      "sources": .array([]), "contentSources": .array([]),
      "requestedSources": .array([.string("notes"), .string("mail")]),
      "requestedContentSources": .array([.string("mail")]),
    ])
    let decoded = try CloudGrantConsent.decodeGrant(row)
    #expect(decoded.sources.isEmpty && !decoded.pendingApproval)
    #expect(decoded.isActive(on: testDevId, at: Date(timeIntervalSince1970: 1_800_000_000)))

    let client = MockCloudBridgeClient()
    try await client.seedOccupiedSlot(
      slot: 1, deviceId: testDevId, publicKey: Curve25519.Signing.PrivateKey().publicKey)
    var policy = MCPPolicySnapshot(
      policyVersion: 2, local: [.notes, .mail, .photos], remote: [.notes, .mail, .photos])
    policy.localContentSources = [.mail]
    policy.remoteContentSources = [.mail]
    _ = try await client.syncRemotePolicy(deviceId: testDevId, policy: policy)
    await #expect(throws: CloudBridgeError.self) {
      _ = try await client.issuePairingCode(
        deviceId: testDevId, directAccess: .init(sources: [.photos], preview: true))
    }
    let pair = try await client.issuePairingCode(
      deviceId: testDevId, directAccess: .init(sources: [], preview: false))
    try await client.confirmPairing(deviceId: testDevId, requestId: pair.requestId, approved: true)
    let grants = try await client.listGrants(deviceId: testDevId)
    let grant = try #require(grants.first)
    #expect(grant.sources.isEmpty && !grant.allowsPhotoPreview && !grant.pendingApproval)
    #expect(grant.requestedSources == policy.remote)
    #expect(grant.requestedContentSources == [.mail])
    let changed = try await client.updateGrant(
      deviceId: testDevId, grantId: grant.grantId, grantRevision: 1, catalogRevision: 2,
      sources: [.notes], contentSources: [])
    #expect(changed.sources == [.notes])
    #expect(!changed.allowsPhotoPreview)
  }
}
