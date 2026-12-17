import CryptoKit
import Foundation
import RelayCore
import RelayReadModel
import Testing

@testable import RelayMCP

extension LiveCloudClientTests {
  @Test("Only current, consistent encrypted OAuth requests reach consent without credentials")
  func pairingConsentBoundary() async throws {
    let dir = try tempDir("pairing")
    defer { try? FileManager.default.removeItem(at: dir) }
    let signer = Curve25519.Signing.PrivateKey()
    let conn = InMemoryWS()
    let pairs = LockBox<[CloudPairingRequest]>([])
    let (tunnel, publicKey) = try makeTunnel(
      dir: dir, url: "wss://example.invalid/tunnel", epoch: 1, gwKey: signer.publicKey,
      ws: InMemoryWSFactory([conn]), onPair: { request in pairs.update { $0.append(request) } })
    await tunnel.start()
    #expect(await waitUntil { await tunnel.state == .connected })
    let presence = try #require(await conn.sent.first { $0.contains("\"presence\"") })
    let key = try openPresenceHPKE(presence, macPub: publicKey)
    let now = Int64(Date().timeIntervalSince1970)
    let expiry = now + 300
    let client = "11111111-2222-4333-8444-555555555555"
    let origin = "https://assistant.example:8443"
    await tunnel.updatePolicyVersion(2, sessionEpoch: 2)

    func enqueue(
      _ rid: String, replacing: [String: MCPJSONValue] = [:],
      until: Int64, seq: Int? = 1, policy: Int64 = 2
    ) async throws {
      var body: [String: MCPJSONValue] = [
        "requestId": .string(rid), "clientId": .string(client), "origin": .string(origin),
        "expires": .int(until), "scope": .string("mcp:read"),
      ]
      body.merge(replacing) { _, new in new }
      await conn.pushInbound(
        try sealFrame(
          .pairRequest, rid: rid, pt: MCPJSONValue.object(body).serializedString(),
          to: key, by: signer, seq: seq, until: until, policyVersion: policy))
    }

    let bad = "33333333-4444-4555-8666-777777777777"
    try await enqueue(bad, until: expiry, seq: nil)
    try await enqueue(bad, until: expiry, policy: 1)
    try await enqueue(bad, until: now)
    try await enqueue(bad, until: now + 600)
    for replacement: [String: MCPJSONValue] in [
      ["requestId": .string(client)], ["requestId": .null],
      ["expires": .int(expiry - 1)], ["expires": .int(expiry + 1)],
      ["clientId": .string("")], ["clientId": .string("c1\nspoof")],
      ["origin": .string("")], ["origin": .string("http://assistant.example")],
      ["origin": .string("https://assistant.example@other.example")],
      ["origin": .string("https://assistant.example/?code=fixture")],
      ["origin": .string("https://assistant.example\u{202E}")],
      ["origin": .string("https://assistant.example:99999")],
      ["scope": .string("mcp:write")],
    ] {
      try await enqueue(bad, replacing: replacement, until: expiry)
    }
    // A valid frame at the end of the FIFO proves the rejected frames have been processed.
    let good = "55555555-5555-4555-8555-555555555555"
    try await enqueue(good, replacing: ["pairCode": .string("fixture-only")], until: expiry)
    #expect(await waitUntil { pairs.get().last?.requestId == good })
    await tunnel.stop()
    #expect(
      pairs.get() == [
        CloudPairingRequest(
          requestId: good, pairCode: "", clientId: client, origin: origin,
          requestedSources: [], requestsPhotoPreview: false,
          expiresAt: Date(timeIntervalSince1970: Double(expiry)))
      ])
  }
}
