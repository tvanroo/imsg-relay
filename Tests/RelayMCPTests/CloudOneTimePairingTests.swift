import CryptoKit
import Foundation
import RelayReadModel
import Testing

@testable import RelayMCP

@Suite("Single-use Cloud Bridge pairing")
struct CloudOneTimePairingTests {
  @Test("Sign the precise permissions and never downgrade to reusable pairing")
  func signedSingleUse() async throws {
    let dir = try tempDir("single-use-pair")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = idStore(dir)
    let publicKey = try store.publicKey()
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let access = CloudDirectAccess(
      sources: [.messages, .photos], preview: true, assistantSend: true, assistantReceive: true)
    let selection = MCPJSONValue.object([
      "sources": .array([.string("messages"), .string("photos")]), "preview": .bool(true),
      "assistantSend": .bool(true), "assistantReceive": .bool(true),
    ])
    let valid: [String: MCPJSONValue] = [
      "pairCode": .string("mrx1-mock-0000-0001"), "expires": .int(1_800_000_600),
      "oneTime": .bool(true), "directAccess": selection,
    ]
    for attempt in 0...9 {
      let calls = LockBox(0)
      let client: any CloudBridgeClientProtocol = LiveCloudBridgeClient(
        identityStore: store, entitlementVerifier: EntitlementVerifier(pinnedKeysByKID: [:]),
        transport: MockTransport { request in
          calls.update { $0 += 1 }
          #expect(request.url?.path == "/v1/pair")
          #expect(request.httpMethod == "POST")
          #expect(request.value(forHTTPHeaderField: "Idempotency-Key") != nil)
          let body = try #require(request.httpBody)
          let proof = try #require(request.value(forHTTPHeaderField: "Mac-Proof"))
          _ = try DeviceIdentityStore.verifyMacProof(
            proof, publicKey: publicKey, expectedAudience: "https://api.mac-relay.com",
            expectedMethod: "POST", expectedPath: "/v1/pair", expectedBody: body)
          let expected = MCPJSONValue.object(["directAccess": selection, "oneTime": .bool(true)])
          #expect(try MCPJSONValue.parse(body) == expected)
          var reply = valid
          switch attempt {
          case 1: reply.removeValue(forKey: "oneTime")
          case 2: reply["oneTime"] = .bool(false)
          case 3: reply["oneTime"] = .string("true")
          case 4: reply["pairCode"] = .string("mock-0000-0001")
          case 5: reply["directAccess"] = .object([:])
          case 6: reply["expires"] = .int(1_800_000_000)
          case 7: reply["pairCode"] = .string("mrx1-MOCK-0000-0001")
          case 8: reply["pairCode"] = .string("mrx1-mock-0000-0001\n")
          case 9: return .init(statusCode: 400)
          default: break
          }
          return .init(statusCode: 201, body: try JSONEncoder().encode(MCPJSONValue.object(reply)))
        }, initialLicenseId: testLicId, now: { now }, supportsAssistantMessaging: true)
      if attempt == 0 {
        let ticket = try await client.issuePairingCode(
          deviceId: testDevId, directAccess: access, oneTime: true)
        #expect(ticket.oneTime)
        #expect(ticket.expiresAt == now.addingTimeInterval(600))
        #expect(ticket.requestedSources == access.sources)
        #expect(ticket.requestsPhotoPreview)
        #expect(ticket.requestsAssistantSend && ticket.requestsAssistantReceive)
      } else {
        await #expect(throws: LiveCloudClientError.self) {
          try await client.issuePairingCode(
            deviceId: testDevId, directAccess: access, oneTime: true)
        }
      }
      #expect(calls.get() == 1)
    }
  }

  @Test("Confirming a mock single-use request twice cannot add another connection")
  func mockReplay() async throws {
    let client = MockCloudBridgeClient(supportsAssistantMessaging: true)
    try await client.seedOccupiedSlot(
      slot: 1, deviceId: testDevId, publicKey: Curve25519.Signing.PrivateKey().publicKey)
    _ = try await client.syncRemotePolicy(
      deviceId: testDevId, policy: .init(policyVersion: 2, local: [], remote: []))
    let ticket = try await client.issuePairingCode(
      deviceId: testDevId, directAccess: .init(sources: [], preview: false, assistantReceive: true),
      oneTime: true)
    #expect(ticket.oneTime && ticket.pairCode.hasPrefix("mrx1-"))
    try await client.confirmPairing(
      deviceId: testDevId, requestId: ticket.requestId, approved: true)
    await #expect(throws: CloudBridgeError.self) {
      try await client.confirmPairing(
        deviceId: testDevId, requestId: ticket.requestId, approved: true)
    }
    let grants = try await client.listGrants(deviceId: testDevId)
    #expect(grants.count == 1)
    #expect(grants.first?.allowsAssistantReceive == true)
    #expect(grants.first?.allowsAssistantSend == false)
    #expect(grants.first?.sources.isEmpty == true)
  }
}
