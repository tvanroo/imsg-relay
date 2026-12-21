import CryptoKit
import Foundation
import RelayCore
import RelayReadModel
import Testing

@testable import RelayMCP

extension LiveCloudClientTests {
  @Test func onlyExactNativeLoopbackOriginsAreAccepted() {
    for port in [1024, 8192, 49152, 65535] {
      #expect(CloudTunnelClient.isNativePairingOrigin("http://127.0.0.1:\(port)"))
    }
    for origin in [
      "http://127.0.0.1", "http://127.0.0.1:", "http://127.0.0.1:1023",
      "http://127.0.0.1:65536", "http://127.0.0.1:01024", "http://127.0.0.1:+1024",
      "http://127.0.0.1:1_024", "http://127.0.0.1:１０２４", "http://127.0.0.1:1234\n",
      "http://127.0.0.1:1234/", "http://127.0.0.1:1234/callback", "http://127.0.0.1:1234?",
      "http://127.0.0.1:1234#fragment", "http://user@127.0.0.1:1234", "http://127.0.0.1:1234@host",
      "http://127.0.0.2:1234", "http://127.1:1234", "http://localhost:1234",
      "http://[::1]:1234", "http://127.0.0.1.example:1234", "HTTP://127.0.0.1:1234",
    ] {
      #expect(!CloudTunnelClient.isNativePairingOrigin(origin))
    }
  }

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
      ["origin": .string("http://127.0.0.1:1023")],
      ["origin": .string("http://127.0.0.1:1024/callback")],
      ["origin": .string("https://assistant.example@other.example")],
      ["origin": .string("https://assistant.example/?code=fixture")],
      ["origin": .string("https://assistant.example\u{202E}")],
      ["origin": .string("https://assistant.example:99999")],
      ["scope": .string("mcp:write")],
      ["grantId": .string(client)],
      ["setupReference": .string(String(repeating: "a", count: 64))],
      [
        "grantId": .string(client), "sources": .array([]), "contentSources": .array([]),
        "setupReference": .string("short"),
      ],
      [
        "grantId": .string(client), "sources": .array([]),
        "contentSources": .array([.string("mail")]),
      ],
    ] {
      try await enqueue(bad, replacing: replacement, until: expiry)
    }
    let native = "44444444-4444-4444-8444-444444444444"
    let localOrigin = "http://127.0.0.1:49152"
    try await enqueue(native, replacing: ["origin": .string(localOrigin)], until: expiry)
    // A valid frame at the end of the FIFO proves the rejected frames have been processed.
    let good = "55555555-5555-4555-8555-555555555555"
    try await enqueue(
      good,
      replacing: [
        "pairCode": .string("fixture-only"), "clientName": .string("Gemini"),
        "setupReference": .string(String(repeating: "a", count: 64)),
        "grantId": .string(client), "sources": .array([.string("mail")]),
        "contentSources": .array([.string("mail")]),
      ], until: expiry)
    #expect(await waitUntil { pairs.get().last?.requestId == good })
    await tunnel.stop()
    #expect(
      pairs.get() == [
        CloudPairingRequest(
          requestId: native, pairCode: "", clientId: client, origin: localOrigin,
          requestedSources: [], requestsPhotoPreview: false,
          expiresAt: Date(timeIntervalSince1970: Double(expiry))),
        CloudPairingRequest(
          requestId: good, pairCode: "", clientId: client, origin: origin,
          requestedSources: [.mail], requestsPhotoPreview: false,
          expiresAt: Date(timeIntervalSince1970: Double(expiry)), grantId: client,
          requestedContentSources: [.mail], setupReference: String(repeating: "a", count: 64),
          clientName: "Gemini"),
      ])
  }
}
