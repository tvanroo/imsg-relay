import CryptoKit
import Foundation
import RelayReadModel
import Testing

@testable import RelayMCP

@Suite("Cloud assistant messaging consent")
struct CloudAssistantMessagingTests {
  private let grantID = "cafecafe-beef-4dec-badd-cafebabecafe"

  private func envelope(_ scope: String) -> [String: MCPJSONValue] {
    [
      "grantId": .string(grantID), "scope": .string(scope),
      "sources": .array([]), "contentSources": .array([]),
      "catalogRevision": .int(2), "grantRevision": .int(1), "timeoutMs": .int(900),
    ]
  }

  private func grant(_ scope: String) -> [String: MCPJSONValue] {
    [
      "grantId": .string(grantID), "scope": .string(scope),
      "deviceId": .string(testDevId), "clientId": .string(testLicId),
      "clientName": .string("Fixture"), "status": .string("active"),
      "requestedSources": .array([]), "requestedContentSources": .array([]),
      "sources": .array([]), "contentSources": .array([]),
      "catalogRevision": .int(2), "grantRevision": .int(1),
      "pendingApproval": .bool(false), "expires": .int(2_000_000_000),
    ]
  }

  @Test("Read, preview and both messaging directions are independent")
  func independentScopes() throws {
    for flags in 0..<8 {
      let preview = flags & 1 != 0
      let send = flags & 2 != 0
      let receive = flags & 4 != 0
      var names = ["mcp:read"]
      if preview { names.append("media:preview") }
      if send { names.append("assistant:send") }
      if receive { names.append("assistant:receive") }
      let scope = names.joined(separator: " ")
      var frame = envelope(scope)
      frame["arguments"] = .object(["assistantSend": .bool(true), "assistantReceive": .bool(true)])
      let call = try #require(CloudCallPermissions.decode(frame, deviceID: testDevId))
      #expect(call.canSendMail == send)
      #expect(call.canReceiveMail == receive)
      var view = grant(preview ? "mcp:read media:preview" : "mcp:read")
      if send { view["assistantSend"] = .bool(true) }
      if receive { view["assistantReceive"] = .bool(true) }
      let grant = try CloudGrantConsent.decodeGrant(.object(view))
      #expect(grant.allowsAssistantSend == send)
      #expect(grant.allowsAssistantReceive == receive)
      #expect(grant.allowsPhotoPreview == preview)
      #expect(grant.sources.isEmpty)
      let ticket = try #require(CloudAssistantScope(.array(names.map(MCPJSONValue.string))))
      #expect(ticket.preview == preview)
      #expect(ticket.send == send)
      #expect(ticket.receive == receive)
    }
  }

  @Test("Malformed, legacy and ambiguous messaging permissions cannot be used")
  func denyMalformed() {
    for scope in [
      "assistant:send", "mcp:read assistant:write", "mcp:read assistant:receive assistant:send",
      "mcp:read assistant:send assistant:send", "mcp:read  assistant:send",
      "mcp:read assistant:send ",
      "mcp:read assistant:send media:preview",
    ] {
      #expect(CloudCallPermissions.decode(envelope(scope), deviceID: testDevId) == nil)
      #expect(throws: LiveCloudClientError.self) {
        try CloudGrantConsent.decodeGrant(.object(grant(scope)))
      }
    }
    let scope = "mcp:read assistant:send"
    #expect(throws: LiveCloudClientError.self) {
      try CloudGrantConsent.decodeGrant(.object(grant(scope)))
    }
    for invalid in [MCPJSONValue.null, .string("true"), .int(1), .bool(false)] {
      var malformed = grant("mcp:read")
      malformed["assistantReceive"] = invalid
      #expect(throws: LiveCloudClientError.self) {
        try CloudGrantConsent.decodeGrant(.object(malformed))
      }
    }
    var legacy = grant("mcp:read")
    legacy["assistantSend"] = .bool(true)
    legacy["catalogRevision"] = .int(1)
    #expect(throws: LiveCloudClientError.self) {
      try CloudGrantConsent.decodeGrant(.object(legacy))
    }
    var frame = envelope(scope)
    for key in ["contentSources", "timeoutMs", "grantRevision", "catalogRevision"] {
      frame[key] = nil
    }
    #expect(CloudCallPermissions.decode(frame, deviceID: testDevId) == nil)
    frame["scope"] = .array([.string("mcp:read")])
    #expect(CloudCallPermissions.decode(frame, deviceID: testDevId)?.canSendMail == false)
    #expect(CloudCallPermissions.decode(frame, deviceID: testDevId)?.canReceiveMail == false)
  }

  @Test("Only an exact signed direct selection can yield a usable pairing request")
  func exactEcho() throws {
    let send = CloudDirectAccess(sources: [], preview: false, assistantSend: true)
    let receive = CloudDirectAccess(sources: [], preview: false, assistantReceive: true)
    let both = CloudDirectAccess(
      sources: [], preview: false, assistantSend: true, assistantReceive: true)
    let neither = CloudDirectAccess(sources: [], preview: false)
    for access in [send, receive, both, neither] {
      let body = try MCPJSONValue.parse(JSONSerialization.data(withJSONObject: access.requestBody))
      #expect(body["assistantSend"] == (access.assistantSend ? .bool(true) : nil))
      #expect(body["assistantReceive"] == (access.assistantReceive ? .bool(true) : nil))
      let response = MCPJSONValue.object([
        "directAccess": body, "pairCode": .string("m0ck-abcd-2345"),
        "expires": .int(2_000_000_000),
      ])
      let ticket = try CloudPairingRequest(response: response, directAccess: access)
      #expect(ticket.requestsAssistantSend == access.assistantSend)
      #expect(ticket.requestsAssistantReceive == access.assistantReceive)
      for changed in [send, receive, both, neither] where changed != access {
        #expect(throws: LiveCloudClientError.self) {
          try CloudPairingRequest(response: response, directAccess: changed)
        }
      }
    }
  }

  @Test("A messaging-only Mac can pair without enabling any data source")
  func messagingOnly() async throws {
    let policy = MCPPolicySnapshot(policyVersion: 2, local: [], remote: [])
    let body = try CloudDevicePolicy(policy, supportsAssistantMessaging: true).requestBody
    #expect(body["catalogRevision"] as? Int == 2)
    #expect(body["assistantMessaging"] as? Bool == true)
    #expect(body["remote"] as? [String] == [])
    #expect(body["local"] as? [String] == [])
    #expect(body["assistantSend"] == nil && body["assistantReceive"] == nil)

    let client = MockCloudBridgeClient(supportsAssistantMessaging: true)
    try await client.seedOccupiedSlot(
      slot: 1, deviceId: testDevId, publicKey: Curve25519.Signing.PrivateKey().publicKey)
    _ = try await client.syncRemotePolicy(deviceId: testDevId, policy: policy)
    let ticket = try await client.issuePairingCode(
      deviceId: testDevId, directAccess: .init(sources: [], preview: false, assistantReceive: true))
    try await client.confirmPairing(
      deviceId: testDevId, requestId: ticket.requestId, approved: true)
    let grants = try await client.listGrants(deviceId: testDevId)
    let grant = try #require(grants.first)
    #expect(grant.sources.isEmpty && !grant.allowsAssistantSend && grant.allowsAssistantReceive)
    let updated = try await client.updateGrant(
      deviceId: testDevId, grantId: grant.grantId, grantRevision: 1, catalogRevision: 2,
      sources: [], contentSources: [])
    #expect(updated.allowsAssistantReceive && !updated.allowsAssistantSend)
    let older = try CloudDevicePolicy(policy)
    #expect(!updated.narrowed(to: older).allowsAssistantReceive)
    let oldV2 = try CloudDevicePolicy(.init(policyVersion: 3, local: [.mail], remote: []))
    #expect(oldV2.catalogRevision == 2)
    #expect(oldV2.requestBody["assistantMessaging"] == nil)
    #expect(!updated.narrowed(to: oldV2).allowsAssistantReceive)
    let legacy = MockCloudBridgeClient()
    try await legacy.seedOccupiedSlot(
      slot: 1, deviceId: testDevId, publicKey: Curve25519.Signing.PrivateKey().publicKey)
    _ = try await legacy.syncRemotePolicy(
      deviceId: testDevId, policy: .init(policyVersion: 3, local: [.mail], remote: [.mail]))
    await #expect(throws: CloudBridgeError.self) {
      try await legacy.issuePairingCode(
        deviceId: testDevId, directAccess: .init(sources: [], preview: false, assistantSend: true))
    }
  }

  @Test("The signed policy and tunnel advertise messaging separately from catalog revision two")
  func signedCapabilities() async throws {
    let dir = try tempDir("signed-messaging")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = idStore(dir)
    let publicKey = try store.publicKey()
    for supported in [false, true] {
      let attempts = LockBox<[String]>([])
      let client = LiveCloudBridgeClient(
        identityStore: store, entitlementVerifier: EntitlementVerifier(pinnedKeysByKID: [:]),
        transport: MockTransport { request in
          let path = try #require(request.url?.path)
          let method = try #require(request.httpMethod)
          let data = try #require(request.httpBody)
          let proof = try #require(request.value(forHTTPHeaderField: "Mac-Proof"))
          _ = try DeviceIdentityStore.verifyMacProof(
            proof, publicKey: publicKey, expectedAudience: "https://api.mac-relay.com",
            expectedMethod: method, expectedPath: path, expectedBody: data)
          let body = try MCPJSONValue.parse(data)
          #expect(body["catalogRevision"] == .int(2))
          #expect(body["assistantSend"] == nil && body["assistantReceive"] == nil)
          if body["assistantMessaging"] != nil {
            #expect(body["assistantMessaging"] == .bool(true))
            attempts.update { $0.append(path + "+messaging") }
            return .init(statusCode: 400)
          }
          attempts.update { $0.append(path) }
          if path == "/v1/policy" {
            return .init(statusCode: 200, body: Data(#"{"policyVersion":2,"sessionEpoch":3}"#.utf8))
          }
          let tunnel =
            #"{"wss":"wss://example.org/mcp","expires":2000000000,"replyGroup":"reply_grp_0123456789abcdef","sessionEpoch":3}"#
          return .init(statusCode: 200, body: Data(tunnel.utf8))
        }, initialLicenseId: testLicId, supportsAssistantMessaging: supported)
      let policy = MCPPolicySnapshot(policyVersion: 2, local: [.mail], remote: [])
      _ = try await client.syncRemotePolicy(deviceId: testDevId, policy: policy)
      _ = try await client.negotiateTunnel(
        deviceId: testDevId, ephemeralPublicKey: Curve25519.KeyAgreement.PrivateKey().publicKey,
        policyVersion: 2)
      let expected = ["/v1/policy", "/v1/tunnel"].flatMap {
        supported ? [$0 + "+messaging", $0] : [$0]
      }
      #expect(attempts.get() == expected)
    }
  }
}
