import CryptoKit
import Foundation

public enum BridgeFrameKind: String, Codable, Hashable, Sendable {
  case call
  case result
  case presence
  case pairRequest = "pair_request"

  public var hpkeInfo: Data { Data("mac-relay-v1/\(rawValue)".utf8) }
  public var isEncrypted: Bool { self != .presence }
}

public enum BridgePresenceStatus: String, Codable, Hashable, Sendable {
  case awake
  case sleeping
  case closing
}

public enum BridgeEnvelopeCryptoError: Error, Equatable, Sendable {
  case invalidSchema(String)
  case invalidKey(String)
  case invalidSignature
  case expired(until: Int64, now: Int64)
  case replayDetected
  case deviceMismatch
  case epochMismatch
  case requestIDMismatch
  case groupMismatch
  case kindMismatch
  case payloadTooLarge(Int)
  case decryptFailed
  case invalidJSONNumber
}

public enum CanonicalJSONValue: Equatable, Sendable {
  case null
  case bool(Bool)
  case integer(Int64)
  case double(Double)
  case string(String)
  case array([CanonicalJSONValue])
  case object([String: CanonicalJSONValue])
}

/// RFC 8785 (JCS) canonical JSON serializer matching UTF-16 code-unit key order.
public enum CanonicalJSON {
  public static func serialize(_ value: CanonicalJSONValue) throws -> String {
    var out = ""
    try append(value, to: &out)
    return out
  }

  public static func serializeBytes(_ value: CanonicalJSONValue) throws -> Data {
    Data(try serialize(value).utf8)
  }

  private static func append(_ value: CanonicalJSONValue, to out: inout String) throws {
    switch value {
    case .null:
      out.append("null")
    case .bool(let flag):
      out.append(flag ? "true" : "false")
    case .integer(let intValue):
      out.append(String(intValue))
    case .double(let doubleValue):
      guard doubleValue.isFinite else { throw BridgeEnvelopeCryptoError.invalidJSONNumber }
      if doubleValue == 0 {
        out.append("0")
      } else if doubleValue.rounded(.towardZero) == doubleValue,
        doubleValue >= -9_007_199_254_740_991, doubleValue <= 9_007_199_254_740_991
      {
        out.append(String(Int64(doubleValue)))
      } else {
        out.append(String(doubleValue))
      }
    case .string(let text):
      appendEscapedString(text, to: &out)
    case .array(let elements):
      out.append("[")
      for (index, element) in elements.enumerated() {
        if index > 0 { out.append(",") }
        try append(element, to: &out)
      }
      out.append("]")
    case .object(let dict):
      let sortedKeys = dict.keys.sorted { $0.utf16.lexicographicallyPrecedes($1.utf16) }
      out.append("{")
      for (index, key) in sortedKeys.enumerated() {
        if index > 0 { out.append(",") }
        appendEscapedString(key, to: &out)
        out.append(":")
        if let child = dict[key] { try append(child, to: &out) }
      }
      out.append("}")
    }
  }

  private static func appendEscapedString(_ string: String, to out: inout String) {
    out.append("\"")
    for scalar in string.unicodeScalars {
      switch scalar.value {
      case 0x22: out.append("\\\"")
      case 0x5C: out.append("\\\\")
      case 0x08: out.append("\\b")
      case 0x0C: out.append("\\f")
      case 0x0A: out.append("\\n")
      case 0x0D: out.append("\\r")
      case 0x09: out.append("\\t")
      case 0x00...0x1F: out.append(String(format: "\\u%04x", scalar.value))
      default: out.unicodeScalars.append(scalar)
      }
    }
    out.append("\"")
  }
}

public struct BridgeEnvelope: Codable, Equatable, Sendable {
  public let v: Int
  public let kind: BridgeFrameKind
  public let rid: String?
  public let deviceId: String
  public let epoch: Int64
  public let policyVersion: Int64
  public let until: Int64
  public let key: String
  public let nonce: String?
  public let sealed: String?
  public let signature: String
  public let replyGroup: String?
  public let status: BridgePresenceStatus?

  public init(
    v: Int = 1, kind: BridgeFrameKind, rid: String? = nil, deviceId: String,
    epoch: Int64, policyVersion: Int64, until: Int64, key: String,
    nonce: String? = nil, sealed: String? = nil, signature: String,
    replyGroup: String? = nil, status: BridgePresenceStatus? = nil
  ) {
    (self.v, self.kind, self.rid, self.deviceId, self.epoch, self.policyVersion) =
      (v, kind, rid, deviceId, epoch, policyVersion)
    (self.until, self.key, self.nonce, self.sealed, self.signature, self.replyGroup, self.status) =
      (until, key, nonce, sealed, signature, replyGroup, status)
  }

  public static func decodeValidated(from data: Data) throws -> BridgeEnvelope {
    let rawObject = try JSONSerialization.jsonObject(with: data, options: [])
    guard let dict = rawObject as? [String: Any] else {
      throw BridgeEnvelopeCryptoError.invalidSchema("Envelope must be a JSON object")
    }
    let envelope = try JSONDecoder().decode(BridgeEnvelope.self, from: data)
    guard Set(dict.keys) == BridgeEnvelopeValidation.allowedKeys(for: envelope.kind) else {
      throw BridgeEnvelopeCryptoError.invalidSchema("Unexpected or missing fields")
    }
    try envelope.validateSchema()
    return envelope
  }

  public func validateSchema() throws {
    guard v == 1 else { throw BridgeEnvelopeCryptoError.invalidSchema("v must be 1") }
    guard BridgeEnvelopeValidation.isLowercaseUUID(deviceId) else {
      throw BridgeEnvelopeCryptoError.invalidSchema("deviceId must be a lowercase UUID")
    }
    guard (0...BridgeEnvelopeCrypto.maxSafeInt).contains(epoch),
      (0...BridgeEnvelopeCrypto.maxSafeInt).contains(policyVersion),
      (0...BridgeEnvelopeCrypto.maxUntilSeconds).contains(until)
    else {
      throw BridgeEnvelopeCryptoError.invalidSchema("Integer header field out of bounds")
    }
    guard key.count == 43, Base64URLCodec.decode(key)?.count == 32 else {
      throw BridgeEnvelopeCryptoError.invalidSchema("key must decode to 32 bytes")
    }
    guard signature.count == 86, Base64URLCodec.decode(signature)?.count == 64 else {
      throw BridgeEnvelopeCryptoError.invalidSchema("signature must decode to 64 bytes")
    }
    try validateKindSpecificFields()
  }

  private func validateKindSpecificFields() throws {
    if kind == .presence {
      guard status != nil, rid == nil, nonce == nil, sealed == nil, replyGroup == nil else {
        throw BridgeEnvelopeCryptoError.invalidSchema("Invalid fields for presence frame")
      }
      return
    }
    guard status == nil, let rid, BridgeEnvelopeValidation.isLowercaseUUID(rid) else {
      throw BridgeEnvelopeCryptoError.invalidSchema("rid must be a lowercase UUID")
    }
    guard let nonce, nonce.count == 16, Base64URLCodec.decode(nonce)?.count == 12 else {
      throw BridgeEnvelopeCryptoError.invalidSchema("nonce must decode to 12 bytes")
    }
    guard let sealed else { throw BridgeEnvelopeCryptoError.invalidSchema("sealed is required") }
    if sealed.count > BridgeEnvelopeCrypto.maxSealedLength {
      throw BridgeEnvelopeCryptoError.payloadTooLarge(sealed.count)
    }
    guard sealed.count >= BridgeEnvelopeCrypto.minSealedLength,
      Base64URLCodec.decode(sealed) != nil
    else {
      throw BridgeEnvelopeCryptoError.invalidSchema("sealed must be >= 22 base64url chars")
    }
    if kind == .call {
      guard let replyGroup, BridgeEnvelopeValidation.isBase64URL(replyGroup, min: 22, max: 64)
      else {
        throw BridgeEnvelopeCryptoError.invalidSchema("replyGroup must be 22..64 base64url chars")
      }
    } else if replyGroup != nil {
      throw BridgeEnvelopeCryptoError.invalidSchema("replyGroup only permitted on call frames")
    }
  }

  public func aadObject() throws -> CanonicalJSONValue {
    guard kind.isEncrypted, let rid, let nonce else {
      throw BridgeEnvelopeCryptoError.invalidSchema("Presence frames do not have HPKE AAD")
    }
    return try Self.makeAADObject(
      v: v, kind: kind, rid: rid, deviceId: deviceId, epoch: epoch,
      policyVersion: policyVersion, until: until, nonce: nonce, replyGroup: replyGroup)
  }

  static func makeAADObject(
    v: Int, kind: BridgeFrameKind, rid: String, deviceId: String, epoch: Int64,
    policyVersion: Int64, until: Int64, nonce: String, replyGroup: String?
  ) throws -> CanonicalJSONValue {
    var fields: [String: CanonicalJSONValue] = [
      "v": .integer(Int64(v)), "kind": .string(kind.rawValue), "rid": .string(rid),
      "deviceId": .string(deviceId), "epoch": .integer(epoch),
      "policyVersion": .integer(policyVersion), "until": .integer(until), "nonce": .string(nonce),
    ]
    if kind == .call, let replyGroup { fields["replyGroup"] = .string(replyGroup) }
    return .object(fields)
  }

  public func unsignedObject() throws -> CanonicalJSONValue {
    var fields: [String: CanonicalJSONValue] = [
      "v": .integer(Int64(v)), "kind": .string(kind.rawValue),
      "deviceId": .string(deviceId), "epoch": .integer(epoch),
      "policyVersion": .integer(policyVersion), "key": .string(key),
      "until": .integer(until),
    ]
    if let rid { fields["rid"] = .string(rid) }
    if let nonce { fields["nonce"] = .string(nonce) }
    if let sealed { fields["sealed"] = .string(sealed) }
    if let replyGroup { fields["replyGroup"] = .string(replyGroup) }
    if let status { fields["status"] = .string(status.rawValue) }
    return .object(fields)
  }
}

public final class BridgeReplayCache: @unchecked Sendable {
  private struct Entry {
    let key: String
    let expiresAt: Int64
  }

  private let lock = NSLock()
  private let maxEntries: Int
  private let maxTtlSeconds: Int64
  private var entries: [Entry] = []
  private var indexByKey: [String: Int64] = [:]

  public init(maxEntries: Int = 10_000, maxTtlSeconds: Int64 = 300) throws {
    guard maxEntries >= 1, maxTtlSeconds >= 1 else {
      throw BridgeEnvelopeCryptoError.invalidSchema("Replay cache bounds must be >= 1")
    }
    self.maxEntries = maxEntries
    self.maxTtlSeconds = maxTtlSeconds
  }

  public var count: Int { lock.withLock { indexByKey.count } }

  public func checkAndRecord(
    deviceId: String, kind: BridgeFrameKind, nonce: String, until: Int64,
    nowSeconds: Int64 = Int64(Date().timeIntervalSince1970)
  ) -> Bool {
    lock.withLock {
      entries.removeAll { entry in
        if entry.expiresAt < nowSeconds {
          indexByKey.removeValue(forKey: entry.key)
          return true
        }
        return false
      }
      let key = "\(deviceId)\0\(kind.rawValue)\0\(nonce)"
      if let existing = indexByKey[key], existing >= nowSeconds { return false }
      while indexByKey.count >= maxEntries, !entries.isEmpty {
        let evicted = entries.removeFirst()
        indexByKey.removeValue(forKey: evicted.key)
      }
      let boundedExpiry = min(until, nowSeconds + maxTtlSeconds)
      entries.append(Entry(key: key, expiresAt: boundedExpiry))
      indexByKey[key] = boundedExpiry
      return true
    }
  }

  public func consume(
    deviceId: String, kind: BridgeFrameKind, nonce: String, until: Int64,
    nowSeconds: Int64 = Int64(Date().timeIntervalSince1970)
  ) throws {
    let ok = checkAndRecord(
      deviceId: deviceId, kind: kind, nonce: nonce, until: until, nowSeconds: nowSeconds)
    guard ok else { throw BridgeEnvelopeCryptoError.replayDetected }
  }
}

public enum BridgeOpenedFrame: Equatable, Sendable {
  case encrypted(envelope: BridgeEnvelope, plaintext: Data)
  case presence(envelope: BridgeEnvelope, ephemeralPublicKey: Data, status: BridgePresenceStatus)
}

public enum BridgeEnvelopeCrypto {
  public static let maxSafeInt: Int64 = 9_007_199_254_740_991
  public static let maxUntilSeconds: Int64 = 253_402_300_799
  public static let minSealedLength = 22
  public static let maxSealedLength = 940_000
  public static let maxPlaintextBytes = 704_984

  public static let ciphersuite = HPKE.Ciphersuite(
    kem: .Curve25519_HKDF_SHA256, kdf: .HKDF_SHA256, aead: .AES_GCM_256)

  public static func sealEncrypted(
    kind: BridgeFrameKind, rid: String, deviceId: String, epoch: Int64,
    policyVersion: Int64, until: Int64, replyGroup: String? = nil, plaintext: Data,
    recipientPublicKey: Curve25519.KeyAgreement.PublicKey,
    signingPrivateKey: Curve25519.Signing.PrivateKey, nonce: Data? = nil
  ) throws -> BridgeEnvelope {
    guard kind.isEncrypted else { throw BridgeEnvelopeCryptoError.kindMismatch }
    guard plaintext.count <= maxPlaintextBytes else {
      throw BridgeEnvelopeCryptoError.payloadTooLarge(plaintext.count)
    }
    let nonceBytes = nonce ?? randomBytes(count: 12)
    guard nonceBytes.count == 12 else {
      throw BridgeEnvelopeCryptoError.invalidSchema("nonce must be 12 bytes")
    }
    let nonceB64 = Base64URLCodec.encode(nonceBytes)
    let aadBytes = try CanonicalJSON.serializeBytes(
      try BridgeEnvelope.makeAADObject(
        v: 1, kind: kind, rid: rid, deviceId: deviceId, epoch: epoch,
        policyVersion: policyVersion, until: until, nonce: nonceB64, replyGroup: replyGroup))
    var sender = try HPKE.Sender(
      recipientKey: recipientPublicKey, ciphersuite: ciphersuite, info: kind.hpkeInfo)
    let ciphertext = try sender.seal(plaintext, authenticating: aadBytes)
    let sealedB64 = Base64URLCodec.encode(ciphertext)
    guard sealedB64.count <= maxSealedLength else {
      throw BridgeEnvelopeCryptoError.payloadTooLarge(sealedB64.count)
    }
    let keyB64 = Base64URLCodec.encode(sender.encapsulatedKey)
    return try buildSignedEnvelope(
      kind: kind, rid: rid, deviceId: deviceId, epoch: epoch, policyVersion: policyVersion,
      until: until, key: keyB64, nonce: nonceB64, sealed: sealedB64,
      replyGroup: replyGroup, status: nil, signingPrivateKey: signingPrivateKey)
  }

  public static func sealPresence(
    deviceId: String, epoch: Int64, policyVersion: Int64, until: Int64,
    status: BridgePresenceStatus, ephemeralPublicKey: Curve25519.KeyAgreement.PublicKey,
    signingPrivateKey: Curve25519.Signing.PrivateKey
  ) throws -> BridgeEnvelope {
    let keyB64 = Base64URLCodec.encode(ephemeralPublicKey.rawRepresentation)
    return try buildSignedEnvelope(
      kind: .presence, rid: nil, deviceId: deviceId, epoch: epoch, policyVersion: policyVersion,
      until: until, key: keyB64, nonce: nil, sealed: nil,
      replyGroup: nil, status: status, signingPrivateKey: signingPrivateKey)
  }

  private static func buildSignedEnvelope(
    kind: BridgeFrameKind, rid: String?, deviceId: String, epoch: Int64,
    policyVersion: Int64, until: Int64, key: String, nonce: String?, sealed: String?,
    replyGroup: String?, status: BridgePresenceStatus?,
    signingPrivateKey: Curve25519.Signing.PrivateKey
  ) throws -> BridgeEnvelope {
    let unsigned = BridgeEnvelope(
      v: 1, kind: kind, rid: rid, deviceId: deviceId, epoch: epoch, policyVersion: policyVersion,
      until: until, key: key, nonce: nonce, sealed: sealed,
      signature: String(repeating: "A", count: 86), replyGroup: replyGroup, status: status)
    let sigBytes = try signingPrivateKey.signature(
      for: try CanonicalJSON.serializeBytes(try unsigned.unsignedObject()))
    let finalEnvelope = BridgeEnvelope(
      v: 1, kind: kind, rid: rid, deviceId: deviceId, epoch: epoch, policyVersion: policyVersion,
      until: until, key: key, nonce: nonce, sealed: sealed,
      signature: Base64URLCodec.encode(sigBytes), replyGroup: replyGroup, status: status)
    try finalEnvelope.validateSchema()
    return finalEnvelope
  }

  public static func open(
    envelope: BridgeEnvelope, verifyingPublicKey: Curve25519.Signing.PublicKey,
    recipientPrivateKey: Curve25519.KeyAgreement.PrivateKey? = nil,
    nowSeconds: Int64 = Int64(Date().timeIntervalSince1970),
    expectedKind: BridgeFrameKind? = nil, expectedDeviceId: String? = nil,
    expectedEpoch: Int64? = nil, minEpoch: Int64? = nil,
    expectedRid: String? = nil, expectedReplyGroup: String? = nil,
    replayCache: BridgeReplayCache? = nil
  ) throws -> BridgeOpenedFrame {
    try envelope.validateSchema()
    if let expectedKind, envelope.kind != expectedKind {
      throw BridgeEnvelopeCryptoError.kindMismatch
    }
    if let expectedDeviceId, envelope.deviceId != expectedDeviceId {
      throw BridgeEnvelopeCryptoError.deviceMismatch
    }
    if let expectedEpoch, envelope.epoch != expectedEpoch {
      throw BridgeEnvelopeCryptoError.epochMismatch
    }
    if let minEpoch, envelope.epoch < minEpoch { throw BridgeEnvelopeCryptoError.epochMismatch }
    if let expectedRid, envelope.rid != expectedRid {
      throw BridgeEnvelopeCryptoError.requestIDMismatch
    }
    if let expectedReplyGroup, envelope.kind != .call || envelope.replyGroup != expectedReplyGroup {
      throw BridgeEnvelopeCryptoError.groupMismatch
    }
    guard envelope.until >= nowSeconds else {
      throw BridgeEnvelopeCryptoError.expired(until: envelope.until, now: nowSeconds)
    }

    let signedBytes = try CanonicalJSON.serializeBytes(try envelope.unsignedObject())
    guard let signatureData = Base64URLCodec.decode(envelope.signature),
      verifyingPublicKey.isValidSignature(signatureData, for: signedBytes)
    else { throw BridgeEnvelopeCryptoError.invalidSignature }

    if envelope.kind == .presence {
      guard let ephemeralData = Base64URLCodec.decode(envelope.key), let status = envelope.status
      else {
        throw BridgeEnvelopeCryptoError.invalidSchema("Invalid presence payload")
      }
      return .presence(envelope: envelope, ephemeralPublicKey: ephemeralData, status: status)
    }

    guard let nonce = envelope.nonce, let sealed = envelope.sealed else {
      throw BridgeEnvelopeCryptoError.invalidSchema("Missing nonce or sealed payload")
    }
    if let replayCache {
      try replayCache.consume(
        deviceId: envelope.deviceId, kind: envelope.kind, nonce: nonce,
        until: envelope.until, nowSeconds: nowSeconds)
    }
    guard let recipientPrivateKey else {
      throw BridgeEnvelopeCryptoError.invalidKey(
        "recipientPrivateKey required for encrypted frames")
    }
    guard let encData = Base64URLCodec.decode(envelope.key),
      let ctData = Base64URLCodec.decode(sealed)
    else { throw BridgeEnvelopeCryptoError.invalidSchema("Invalid key or sealed base64url") }

    let aadBytes = try CanonicalJSON.serializeBytes(try envelope.aadObject())
    do {
      var recipient = try HPKE.Recipient(
        privateKey: recipientPrivateKey, ciphersuite: ciphersuite,
        info: envelope.kind.hpkeInfo, encapsulatedKey: encData)
      return .encrypted(
        envelope: envelope, plaintext: try recipient.open(ctData, authenticating: aadBytes))
    } catch {
      throw BridgeEnvelopeCryptoError.decryptFailed
    }
  }

  private static func randomBytes(count: Int) -> Data {
    var rng = SystemRandomNumberGenerator()
    var bytes = [UInt8](repeating: 0, count: count)
    for index in bytes.indices { bytes[index] = rng.next() }
    return Data(bytes)
  }
}

private enum BridgeEnvelopeValidation {
  private static let baseKeys: Set<String> = [
    "v", "kind", "deviceId", "epoch", "policyVersion", "key", "until", "signature",
  ]

  static func allowedKeys(for kind: BridgeFrameKind) -> Set<String> {
    switch kind {
    case .call: return baseKeys.union(["rid", "nonce", "sealed", "replyGroup"])
    case .result, .pairRequest: return baseKeys.union(["rid", "nonce", "sealed"])
    case .presence: return baseKeys.union(["status"])
    }
  }

  static func isLowercaseUUID(_ value: String) -> Bool {
    guard value.count == 36 else { return false }
    for (index, byte) in value.utf8.enumerated() {
      if index == 8 || index == 13 || index == 18 || index == 23 {
        guard byte == 0x2D else { return false }
      } else {
        guard (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x66) else {
          return false
        }
      }
    }
    return true
  }

  static func isBase64URL(_ value: String, min: Int, max: Int) -> Bool {
    guard value.count >= min, value.count <= max else { return false }
    return value.utf8.allSatisfy {
      ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A)
        || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2D || $0 == 0x5F
    }
  }
}
