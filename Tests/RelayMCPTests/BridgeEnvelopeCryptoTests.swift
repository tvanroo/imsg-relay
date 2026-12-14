import CryptoKit
import Foundation
import Testing

@testable import RelayMCP

private struct HPKEVectorFixture: Decodable {
  struct Keys: Decodable {
    let gatewaySigningPrivateKeyBase64Url: String
    let gatewaySigningPublicKeyBase64Url: String
    let gatewayHpkePrivateKeyBase64Url: String
    let gatewayHpkePublicKeyBase64Url: String
    let macSigningPrivateKeyBase64Url: String
    let macSigningPublicKeyBase64Url: String
    let macHpkePrivateKeyBase64Url: String
    let macHpkePublicKeyBase64Url: String
  }

  struct Vector: Decodable {
    let name: String
    let kind: BridgeFrameKind
    let aadCanonicalJson: String?
    let signedCanonicalJson: String?
    let plaintextUtf8: String?
    let verifyingPublicKeyBase64Url: String
    let recipientPrivateKeyBase64Url: String?
    let envelope: BridgeEnvelope
  }

  let nowSeconds: Int64
  let keys: Keys
  let vectors: [Vector]
}

@Suite("Bridge Envelope Crypto")
struct BridgeEnvelopeCryptoTests {
  private static let nowSeconds: Int64 = 1_700_000_000
  private static let deviceId = "11111111-2222-4333-8444-555555555555"
  private static let replyGroup = "reply_grp_0123456789abcdef"

  @Test("Swift seals and opens all 4 frame kinds")
  func swiftRoundTripAllKinds() throws {
    let gatewaySign = Curve25519.Signing.PrivateKey()
    let gatewayHpke = Curve25519.KeyAgreement.PrivateKey()
    let macSign = Curve25519.Signing.PrivateKey()
    let macHpke = Curve25519.KeyAgreement.PrivateKey()
    let replayCache = try BridgeReplayCache()

    let callEnv = try BridgeEnvelopeCrypto.sealEncrypted(
      kind: .call, rid: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee", deviceId: Self.deviceId,
      epoch: 4, policyVersion: 2, until: Self.nowSeconds + 30, replyGroup: Self.replyGroup,
      plaintext: Data(#"{"name":"items_list"}"#.utf8),
      recipientPublicKey: macHpke.publicKey, signingPrivateKey: gatewaySign)
    let openedCall = try BridgeEnvelopeCrypto.open(
      envelope: callEnv, verifyingPublicKey: gatewaySign.publicKey,
      recipientPrivateKey: macHpke, nowSeconds: Self.nowSeconds,
      expectedKind: .call, expectedDeviceId: Self.deviceId, expectedEpoch: 4,
      expectedReplyGroup: Self.replyGroup, replayCache: replayCache)
    #expect(
      openedCall == .encrypted(envelope: callEnv, plaintext: Data(#"{"name":"items_list"}"#.utf8)))

    let resultEnv = try BridgeEnvelopeCrypto.sealEncrypted(
      kind: .result, rid: "bbbbbbbb-cccc-4ddd-8eee-ffffffffffff", deviceId: Self.deviceId,
      epoch: 4, policyVersion: 2, until: Self.nowSeconds + 30,
      plaintext: Data(#"{"resultType":"complete"}"#.utf8),
      recipientPublicKey: gatewayHpke.publicKey, signingPrivateKey: macSign)
    let openedResult = try BridgeEnvelopeCrypto.open(
      envelope: resultEnv, verifyingPublicKey: macSign.publicKey,
      recipientPrivateKey: gatewayHpke, nowSeconds: Self.nowSeconds, replayCache: replayCache)
    #expect(
      openedResult
        == .encrypted(envelope: resultEnv, plaintext: Data(#"{"resultType":"complete"}"#.utf8)))

    let pairEnv = try BridgeEnvelopeCrypto.sealEncrypted(
      kind: .pairRequest, rid: "cccccccc-dddd-4eee-8fff-000000000000", deviceId: Self.deviceId,
      epoch: 4, policyVersion: 2, until: Self.nowSeconds + 120,
      plaintext: Data(#"{"clientId":"c1"}"#.utf8),
      recipientPublicKey: macHpke.publicKey, signingPrivateKey: gatewaySign)
    let openedPair = try BridgeEnvelopeCrypto.open(
      envelope: pairEnv, verifyingPublicKey: gatewaySign.publicKey,
      recipientPrivateKey: macHpke, nowSeconds: Self.nowSeconds, replayCache: replayCache)
    #expect(
      openedPair == .encrypted(envelope: pairEnv, plaintext: Data(#"{"clientId":"c1"}"#.utf8)))

    let presenceEnv = try BridgeEnvelopeCrypto.sealPresence(
      deviceId: Self.deviceId, epoch: 4, policyVersion: 2, until: Self.nowSeconds + 25,
      status: .awake, ephemeralPublicKey: macHpke.publicKey, signingPrivateKey: macSign)
    let openedPresence = try BridgeEnvelopeCrypto.open(
      envelope: presenceEnv, verifyingPublicKey: macSign.publicKey, nowSeconds: Self.nowSeconds)
    #expect(
      openedPresence
        == .presence(
          envelope: presenceEnv, ephemeralPublicKey: macHpke.publicKey.rawRepresentation,
          status: .awake))
  }

  @Test("CanonicalJSON follows RFC 8785 UTF-16 key ordering and string escaping")
  func canonicalJSONOrderingAndEscaping() throws {
    let value: CanonicalJSONValue = .object([
      "\u{10000}": .integer(1),
      "\u{E000}": .integer(2),
      "/": .string("a/b"),
      "b": .array([.integer(1), .double(-0.0), .bool(true), .null]),
      "a": .string("\t\n\u{01}"),
    ])
    let serialized = try CanonicalJSON.serialize(value)
    #expect(
      serialized
        == "{\"\\/\":\"a/b\",\"a\":\"\\t\\n\\u0001\",\"b\":[1,0,true,null],\"\u{10000}\":1,\"\u{E000}\":2}"
        .replacingOccurrences(of: "\\/", with: "/"))
    #expect(throws: BridgeEnvelopeCryptoError.invalidJSONNumber) {
      try CanonicalJSON.serialize(.double(.infinity))
    }
  }

  @Test("Node -> Swift cross-language HPKE test vectors open and verify")
  func nodeToSwiftCrossLanguageVectors() throws {
    let fixtureData = try loadNodeVectorsData()
    let fixture = try JSONDecoder().decode(HPKEVectorFixture.self, from: fixtureData)
    let replayCache = try BridgeReplayCache()
    #expect(fixture.vectors.count == 4)

    for vector in fixture.vectors {
      let encodedEnvelope = try JSONEncoder().encode(vector.envelope)
      let decoded = try BridgeEnvelope.decodeValidated(from: encodedEnvelope)
      if let expectedSigned = vector.signedCanonicalJson {
        #expect(try CanonicalJSON.serialize(try decoded.unsignedObject()) == expectedSigned)
      }
      if let expectedAAD = vector.aadCanonicalJson {
        #expect(try CanonicalJSON.serialize(try decoded.aadObject()) == expectedAAD)
      }

      let verifyKeyData = try #require(Base64URLCodec.decode(vector.verifyingPublicKeyBase64Url))
      let verifyingKey = try Curve25519.Signing.PublicKey(rawRepresentation: verifyKeyData)
      let recipientKey: Curve25519.KeyAgreement.PrivateKey? =
        try vector.recipientPrivateKeyBase64Url
        .map { b64 in
          let raw = try #require(Base64URLCodec.decode(b64))
          return try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw)
        }

      let opened = try BridgeEnvelopeCrypto.open(
        envelope: decoded, verifyingPublicKey: verifyingKey, recipientPrivateKey: recipientKey,
        nowSeconds: fixture.nowSeconds, expectedDeviceId: Self.deviceId, expectedEpoch: 7,
        replayCache: replayCache)

      switch opened {
      case .encrypted(_, let plaintext):
        #expect(String(decoding: plaintext, as: UTF8.self) == vector.plaintextUtf8)
      case .presence(_, let ephemeralKey, let status):
        #expect(status == .awake)
        #expect(Base64URLCodec.encode(ephemeralKey) == fixture.keys.macHpkePublicKeyBase64Url)
      }
    }
  }

  @Test("Swift -> Node cross-language bidirectional HPKE verification")
  func swiftToNodeCrossLanguageVerification() throws {
    let cloudRoot = Self.siblingCloudRootURL()
    let tsxURL = cloudRoot.appendingPathComponent("node_modules/.bin/tsx")
    let bridgeModuleURL = cloudRoot.appendingPathComponent("src/mcp/hpke-bridge.ts")
    guard FileManager.default.isExecutableFile(atPath: tsxURL.path),
      FileManager.default.fileExists(atPath: bridgeModuleURL.path)
    else { return }

    let fixture = try JSONDecoder().decode(HPKEVectorFixture.self, from: try loadNodeVectorsData())
    let gatewaySign = try Curve25519.Signing.PrivateKey(
      rawRepresentation: try #require(
        Base64URLCodec.decode(fixture.keys.gatewaySigningPrivateKeyBase64Url)))
    let macSign = try Curve25519.Signing.PrivateKey(
      rawRepresentation: try #require(
        Base64URLCodec.decode(fixture.keys.macSigningPrivateKeyBase64Url)))
    let gatewayHpkePub = try Curve25519.KeyAgreement.PublicKey(
      rawRepresentation: try #require(
        Base64URLCodec.decode(fixture.keys.gatewayHpkePublicKeyBase64Url)))
    let macHpkePub = try Curve25519.KeyAgreement.PublicKey(
      rawRepresentation: try #require(Base64URLCodec.decode(fixture.keys.macHpkePublicKeyBase64Url))
    )

    let envelopes: [BridgeEnvelope] = [
      try BridgeEnvelopeCrypto.sealEncrypted(
        kind: .call, rid: "12345678-1234-4234-8234-1234567890ab", deviceId: Self.deviceId,
        epoch: 9, policyVersion: 5, until: Self.nowSeconds + 30, replyGroup: Self.replyGroup,
        plaintext: Data("swift-call-payload".utf8),
        recipientPublicKey: macHpkePub, signingPrivateKey: gatewaySign),
      try BridgeEnvelopeCrypto.sealEncrypted(
        kind: .result, rid: "22345678-1234-4234-8234-1234567890ab", deviceId: Self.deviceId,
        epoch: 9, policyVersion: 5, until: Self.nowSeconds + 30,
        plaintext: Data("swift-result-payload".utf8),
        recipientPublicKey: gatewayHpkePub, signingPrivateKey: macSign),
      try BridgeEnvelopeCrypto.sealPresence(
        deviceId: Self.deviceId, epoch: 9, policyVersion: 5, until: Self.nowSeconds + 25,
        status: .sleeping, ephemeralPublicKey: macHpkePub, signingPrivateKey: macSign),
      try BridgeEnvelopeCrypto.sealEncrypted(
        kind: .pairRequest, rid: "32345678-1234-4234-8234-1234567890ab", deviceId: Self.deviceId,
        epoch: 9, policyVersion: 5, until: Self.nowSeconds + 120,
        plaintext: Data("swift-pair-payload".utf8),
        recipientPublicKey: macHpkePub, signingPrivateKey: gatewaySign),
    ]

    let payloadJSON = try JSONEncoder().encode(
      SwiftToNodePayload(nowSeconds: Self.nowSeconds, keys: fixture.keys, envelopes: envelopes))

    let script = """
      (async () => {
        const { openBridgeFrame, fromBase64Url, BridgeReplayCache } = await import("./src/mcp/hpke-bridge.ts");
        const chunks = [];
        for await (const chunk of process.stdin) chunks.push(chunk);
        const data = JSON.parse(Buffer.concat(chunks).toString("utf8"));
        const cache = new BridgeReplayCache();
        const out = [];
        for (const env of data.envelopes) {
          const isGatewaySigned = env.kind === "call" || env.kind === "pair_request";
          const verifyB64 = isGatewaySigned
            ? data.keys.gatewaySigningPublicKeyBase64Url
            : data.keys.macSigningPublicKeyBase64Url;
          const privB64 = env.kind === "presence"
            ? undefined
            : (env.kind === "result"
              ? data.keys.gatewayHpkePrivateKeyBase64Url
              : data.keys.macHpkePrivateKeyBase64Url);
          const res = await openBridgeFrame({
            envelope: env,
            verifyingPublicKey: fromBase64Url(verifyB64, 32),
            recipientPrivateKey: privB64 ? fromBase64Url(privB64, 32) : undefined,
            nowSeconds: data.nowSeconds,
            expectedEpoch: 9,
            replayCache: cache,
          });
          out.push(res.kind === "presence" ? res.status : Buffer.from(res.plaintext).toString("utf8"));
        }
        process.stdout.write(JSON.stringify(out));
      })().catch((err) => { console.error(err); process.exit(1); });
      """

    let process = Process()
    process.executableURL = tsxURL
    process.currentDirectoryURL = cloudRoot
    process.arguments = ["-e", script]
    let stdinPipe = Pipe()
    let stdoutPipe = Pipe()
    let stderrPipe = Pipe()
    process.standardInput = stdinPipe
    process.standardOutput = stdoutPipe
    process.standardError = stderrPipe
    try process.run()
    stdinPipe.fileHandleForWriting.write(payloadJSON)
    stdinPipe.fileHandleForWriting.closeFile()
    process.waitUntilExit()

    let stderrText = String(
      decoding: stderrPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    #expect(process.terminationStatus == 0, "tsx stderr: \(stderrText)")
    let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
    let decoded = try JSONDecoder().decode([String].self, from: stdoutData)
    #expect(
      decoded == ["swift-call-payload", "swift-result-payload", "sleeping", "swift-pair-payload"])
  }

  @Test(
    "Rejects wrong signer, tampered sealed, tampered AAD, expired until, replay, and >940k payload")
  func securityRejections() throws {
    let gatewaySign = Curve25519.Signing.PrivateKey()
    let wrongSign = Curve25519.Signing.PrivateKey()
    let macHpke = Curve25519.KeyAgreement.PrivateKey()
    let replayCache = try BridgeReplayCache(maxEntries: 2, maxTtlSeconds: 60)

    let env = try BridgeEnvelopeCrypto.sealEncrypted(
      kind: .call, rid: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee", deviceId: Self.deviceId,
      epoch: 2, policyVersion: 1, until: Self.nowSeconds + 30, replyGroup: Self.replyGroup,
      plaintext: Data("secret-call".utf8),
      recipientPublicKey: macHpke.publicKey, signingPrivateKey: gatewaySign)

    // Wrong signer fails before replay cache insertion.
    #expect(throws: BridgeEnvelopeCryptoError.invalidSignature) {
      try BridgeEnvelopeCrypto.open(
        envelope: env, verifyingPublicKey: wrongSign.publicKey, recipientPrivateKey: macHpke,
        nowSeconds: Self.nowSeconds, replayCache: replayCache)
    }
    #expect(replayCache.count == 0)

    // Expired until fails before signature check.
    #expect(throws: BridgeEnvelopeCryptoError.expired(until: env.until, now: env.until + 1)) {
      try BridgeEnvelopeCrypto.open(
        envelope: env, verifyingPublicKey: wrongSign.publicKey, recipientPrivateKey: macHpke,
        nowSeconds: env.until + 1)
    }

    // Tampered sealed (re-signed by valid signer) fails HPKE AEAD tag.
    let sealedB64 = try #require(env.sealed)
    var sealedBytes = try #require(Base64URLCodec.decode(sealedB64))
    sealedBytes[0] ^= 0xff
    let tamperedSealed = try reSign(
      BridgeEnvelope(
        v: 1, kind: .call, rid: env.rid, deviceId: env.deviceId, epoch: env.epoch,
        policyVersion: env.policyVersion, until: env.until, key: env.key, nonce: env.nonce,
        sealed: Base64URLCodec.encode(sealedBytes), signature: env.signature,
        replyGroup: env.replyGroup),
      with: gatewaySign)
    #expect(throws: BridgeEnvelopeCryptoError.decryptFailed) {
      try BridgeEnvelopeCrypto.open(
        envelope: tamperedSealed, verifyingPublicKey: gatewaySign.publicKey,
        recipientPrivateKey: macHpke, nowSeconds: Self.nowSeconds)
    }

    // Tampered AAD (epoch & replyGroup, re-signed) fails HPKE AEAD tag.
    let tamperedEpoch = try reSign(
      BridgeEnvelope(
        v: 1, kind: .call, rid: env.rid, deviceId: env.deviceId, epoch: env.epoch + 1,
        policyVersion: env.policyVersion, until: env.until, key: env.key, nonce: env.nonce,
        sealed: env.sealed, signature: env.signature, replyGroup: env.replyGroup),
      with: gatewaySign)
    #expect(throws: BridgeEnvelopeCryptoError.decryptFailed) {
      try BridgeEnvelopeCrypto.open(
        envelope: tamperedEpoch, verifyingPublicKey: gatewaySign.publicKey,
        recipientPrivateKey: macHpke, nowSeconds: Self.nowSeconds)
    }

    let tamperedGroup = try reSign(
      BridgeEnvelope(
        v: 1, kind: .call, rid: env.rid, deviceId: env.deviceId, epoch: env.epoch,
        policyVersion: env.policyVersion, until: env.until, key: env.key, nonce: env.nonce,
        sealed: env.sealed, signature: env.signature, replyGroup: "tampered_group_0123456789abc"),
      with: gatewaySign)
    #expect(throws: BridgeEnvelopeCryptoError.decryptFailed) {
      try BridgeEnvelopeCrypto.open(
        envelope: tamperedGroup, verifyingPublicKey: gatewaySign.publicKey,
        recipientPrivateKey: macHpke, nowSeconds: Self.nowSeconds)
    }

    // Replay detection.
    _ = try BridgeEnvelopeCrypto.open(
      envelope: env, verifyingPublicKey: gatewaySign.publicKey, recipientPrivateKey: macHpke,
      nowSeconds: Self.nowSeconds, replayCache: replayCache)
    #expect(throws: BridgeEnvelopeCryptoError.replayDetected) {
      try BridgeEnvelopeCrypto.open(
        envelope: env, verifyingPublicKey: gatewaySign.publicKey, recipientPrivateKey: macHpke,
        nowSeconds: Self.nowSeconds + 1, replayCache: replayCache)
    }

    // >940,000 byte limit enforced in seal and decode/open.
    let oversizedPlaintext = Data(
      repeating: 0x41, count: BridgeEnvelopeCrypto.maxPlaintextBytes + 1)
    #expect(throws: BridgeEnvelopeCryptoError.payloadTooLarge(oversizedPlaintext.count)) {
      try BridgeEnvelopeCrypto.sealEncrypted(
        kind: .result, rid: "bbbbbbbb-cccc-4ddd-8eee-ffffffffffff", deviceId: Self.deviceId,
        epoch: 1, policyVersion: 1, until: Self.nowSeconds + 30, plaintext: oversizedPlaintext,
        recipientPublicKey: macHpke.publicKey, signingPrivateKey: gatewaySign)
    }
    let oversizedSealed = BridgeEnvelope(
      v: 1, kind: .result, rid: "bbbbbbbb-cccc-4ddd-8eee-ffffffffffff", deviceId: Self.deviceId,
      epoch: 1, policyVersion: 1, until: Self.nowSeconds + 30, key: env.key, nonce: env.nonce,
      sealed: String(repeating: "A", count: BridgeEnvelopeCrypto.maxSealedLength + 1),
      signature: env.signature)
    #expect(
      throws: BridgeEnvelopeCryptoError.payloadTooLarge(BridgeEnvelopeCrypto.maxSealedLength + 1)
    ) {
      try BridgeEnvelopeCrypto.open(
        envelope: oversizedSealed, verifyingPublicKey: gatewaySign.publicKey,
        recipientPrivateKey: macHpke, nowSeconds: Self.nowSeconds)
    }

    // Extra field rejected by decodeValidated.
    let presence = try BridgeEnvelopeCrypto.sealPresence(
      deviceId: Self.deviceId, epoch: 1, policyVersion: 1, until: Self.nowSeconds + 25,
      status: .awake, ephemeralPublicKey: macHpke.publicKey, signingPrivateKey: gatewaySign)
    var dict = try #require(
      try JSONSerialization.jsonObject(with: JSONEncoder().encode(presence)) as? [String: Any])
    dict["extra"] = 1
    let extraJSON = try JSONSerialization.data(withJSONObject: dict)
    #expect(throws: BridgeEnvelopeCryptoError.invalidSchema("Unexpected or missing fields")) {
      try BridgeEnvelope.decodeValidated(from: extraJSON)
    }
  }

  private func reSign(_ env: BridgeEnvelope, with key: Curve25519.Signing.PrivateKey) throws
    -> BridgeEnvelope
  {
    let sig = try key.signature(for: try CanonicalJSON.serializeBytes(try env.unsignedObject()))
    return BridgeEnvelope(
      v: env.v, kind: env.kind, rid: env.rid, deviceId: env.deviceId, epoch: env.epoch,
      policyVersion: env.policyVersion, until: env.until, key: env.key, nonce: env.nonce,
      sealed: env.sealed, signature: Base64URLCodec.encode(sig),
      replyGroup: env.replyGroup, status: env.status)
  }

  private static func siblingCloudRootURL() -> URL {
    URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().appendingPathComponent("mac-relay-platform/cloud")
  }

  private func loadNodeVectorsData() throws -> Data {
    let siblingVectors = Self.siblingCloudRootURL().appendingPathComponent(
      "contracts/hpke-test-vectors.json")
    if FileManager.default.fileExists(atPath: siblingVectors.path) {
      return try Data(contentsOf: siblingVectors)
    }
    return Data(Self.embeddedNodeVectorsJSON.utf8)
  }
}

private struct SwiftToNodePayload: Encodable {
  let nowSeconds: Int64
  let keys: HPKEVectorFixture.Keys
  let envelopes: [BridgeEnvelope]
}

extension HPKEVectorFixture.Keys: Encodable {}

extension BridgeEnvelopeCryptoTests {
  private static let embeddedNodeVectorsJSON = """
    {
      "nowSeconds": 1700000000,
      "keys": {
        "gatewaySigningPrivateKeyBase64Url": "EBceJSwzOkFIT1ZdZGtyeYCHjpWco6qxuL_GzdTb4uk",
        "gatewaySigningPublicKeyBase64Url": "yNe3aIMfjdzrNrWhCz-WzBvFUx4qyZ8xaXVgrV62TE4",
        "gatewayHpkePrivateKeyBase64Url": "e2tFnJRgsAzHLidVV9SUxCW1hLHO4A38s9Za8CRRk1I",
        "gatewayHpkePublicKeyBase64Url": "vUZyNuVI9stjBXMHThdgfmhbOTu1i6DzRJe2gHtqw1Y",
        "macSigningPrivateKeyBase64Url": "QEdOVVxjanF4f4aNlJuiqbC3vsXM09rh6O_2_QQLEhk",
        "macSigningPublicKeyBase64Url": "c2wIX5L0D2Ym5sngM6d9T5QsrnHlR50EF8vFYnaMe2E",
        "macHpkePrivateKeyBase64Url": "-OTK6eK_UEquscYPOHBJ3UyNIKSnNaRHp3uaJHedxK0",
        "macHpkePublicKeyBase64Url": "h8YPyBuW-dC619N3v53Piaxh0awGgm4j_S-FlhOE024"
      },
      "vectors": [
        {
          "name": "call", "kind": "call",
          "plaintextUtf8": "{\\"grantId\\":\\"grant-01\\",\\"sources\\":[\\"messages\\",\\"notes\\"],\
    \\"scope\\":[\\"mcp:read\\"],\\"name\\":\\"items_list\\",\
    \\"arguments\\":{\\"source\\":\\"messages\\",\\"limit\\":10},\
    \\"returnKey\\":\\"vUZyNuVI9stjBXMHThdgfmhbOTu1i6DzRJe2gHtqw1Y\\"}",
          "verifyingPublicKeyBase64Url": "yNe3aIMfjdzrNrWhCz-WzBvFUx4qyZ8xaXVgrV62TE4",
          "recipientPrivateKeyBase64Url": "-OTK6eK_UEquscYPOHBJ3UyNIKSnNaRHp3uaJHedxK0",
          "envelope": {
            "v": 1, "kind": "call", "rid": "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            "deviceId": "11111111-2222-4333-8444-555555555555", "epoch": 7, "policyVersion": 3,
            "until": 1700000030, "nonce": "oa67yNXi7_wJFiMw",
            "replyGroup": "reply_grp_0123456789abcdef",
            "key": "8nd6PyM5z0ZKklthFTocX60swhy_NciHv45NoV5wKCE",
            "sealed": "7fu3xqYtn5y06lbj4tbEcBYrsa_9NycQh_dP8XoomyyZzHjLzMQq-MICFuU6-tT0AWzw\
    FuituoMuf4ci2wXl2P1gacqQ25Eo6qnH5dmSQfOkSGrhfIA5HZj06VwPmymcO4ICAzXpg0wo4XgXMtsK8AyNh3\
    MJOfxO2RsELRIicq52xnsrVNpBZoMMrWkMTJYfpzMKzGyFUiVSjKSwIZMAnoHYB3TQp4uQDnPF0gz6DF3hie8Bz\
    iDkwhX8w36CIit_UyveJzByrpwa6lzB3OYD6lVMcw-r",
            "signature": "MrF7SCZM0S-p8t7Nnm-mxy4ZydjRm8AWLaOBBK-N4UnrHijTvM3BpGI1GSO9hJ8VGOunrLdZAdcB4iHdCX1KCQ"
          }
        },
        {
          "name": "result", "kind": "result",
          "plaintextUtf8": "{\\"resultType\\":\\"complete\\",\\"isError\\":false,\
    \\"structuredContent\\":{\\"items\\":[{\\"id\\":\\"opaque-1\\",\\"preview\\":\\"Hello/World\\"}],\
    \\"nextCursor\\":null}}",
          "verifyingPublicKeyBase64Url": "c2wIX5L0D2Ym5sngM6d9T5QsrnHlR50EF8vFYnaMe2E",
          "recipientPrivateKeyBase64Url": "e2tFnJRgsAzHLidVV9SUxCW1hLHO4A38s9Za8CRRk1I",
          "envelope": {
            "v": 1, "kind": "result", "rid": "bbbbbbbb-cccc-4ddd-8eee-ffffffffffff",
            "deviceId": "11111111-2222-4333-8444-555555555555", "epoch": 7, "policyVersion": 3,
            "until": 1700000030, "nonce": "sr_M2ebzAA0aJzRB",
            "key": "3-ydmoQxKyQVu1XxbNwVNXwHgHzqLRHNXK7CWiKqLRM",
            "sealed": "pL4mxgyAQNAN9uU2tr9-0u4ieibavq5figLqtiJT_XvDVDLkgOyZyknVjaPyWEZyDBaX\
    9e9nb00dLi4NzMPZXJbxZ_4IqeFyEckNpU40_McgcZrTrtR7Oup2I22jOHcdlsDxCC9uxkCJPGPQIRASbWwct2q\
    CgLispQvZSBt-TYDAmfHT3uSP3IC58XwMmAvUwSWKrYU",
            "signature": "nXbRh626RslidFl2HYzSSGArLWLl2lokypso19ubPm7mIrcP2SFLv3lBMHF03j_s2Yrrhz_eRHSCdqQn56C4AQ"
          }
        },
        {
          "name": "presence", "kind": "presence",
          "verifyingPublicKeyBase64Url": "c2wIX5L0D2Ym5sngM6d9T5QsrnHlR50EF8vFYnaMe2E",
          "envelope": {
            "v": 1, "kind": "presence", "deviceId": "11111111-2222-4333-8444-555555555555",
            "epoch": 7, "policyVersion": 3,
            "key": "h8YPyBuW-dC619N3v53Piaxh0awGgm4j_S-FlhOE024",
            "until": 1700000025, "status": "awake",
            "signature": "MZFFMgcmoL93AJIMzBqxsl-ZKNGv67caHzF50ZEwPpZaJWJIWODObYA4BA5i5Wb4hfZrhHzzRLnykGMkMUb_Dw"
          }
        },
        {
          "name": "pair_request", "kind": "pair_request",
          "plaintextUtf8": "{\\"requestId\\":\\"cccccccc-dddd-4eee-8fff-000000000000\\",\
    \\"clientId\\":\\"client-example-com\\",\\"origin\\":\\"https://client.example.com\\",\
    \\"scope\\":[\\"mcp:read\\",\\"media:preview\\"],\\"expires\\":1700000120}",
          "verifyingPublicKeyBase64Url": "yNe3aIMfjdzrNrWhCz-WzBvFUx4qyZ8xaXVgrV62TE4",
          "recipientPrivateKeyBase64Url": "-OTK6eK_UEquscYPOHBJ3UyNIKSnNaRHp3uaJHedxK0",
          "envelope": {
            "v": 1, "kind": "pair_request", "rid": "cccccccc-dddd-4eee-8fff-000000000000",
            "deviceId": "11111111-2222-4333-8444-555555555555", "epoch": 7, "policyVersion": 3,
            "until": 1700000120, "nonce": "w9Dd6vcEER4rOEVS",
            "key": "RL13vBqCHt01e6clMwy_EcJSq_BOTnJbIc9PXmVUsAQ",
            "sealed": "CE_mHfiPdCszICOlBMsB_cn6gGe7oVItYTsTkSni8AY1ki_4zkcMUd2vZ9c0iGNf8VSY\
    -zzX3CRShdiAHR4z_VUdyMRB9W_dJqje7PeVtIWDlWA-NdAVNeRJhlGi_4AOK3DHCwnX9WEEON-YrfNYT_hDwgt\
    hieQf54ABuan-D-5xTVeRIRttfmLC3_lK989ND25s5An1GWVvR5Fcxv-zeECFYHEf1IlkiBbTCwoDpfZ3ispKGD\
    yHN4fIKi-EpBysZ4izGQ",
            "signature": "ZGtyahrXNz-ghgIBLPcvTTGAdiS6hLpf6NiGrLTPneimtOMWdFbgx-dVQ_rFxn6OP0sGayge-5FFoXIn380qDw"
          }
        }
      ]
    }
    """
}
