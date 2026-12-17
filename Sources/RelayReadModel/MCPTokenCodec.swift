import CryptoKit
import Foundation

public enum MCPTokenError: Error, Equatable, Sendable {
  case malformed
  case decryptionFailed
  case expired
  case sourceMismatch
  case callerMismatch
  case policyVersionMismatch
  case queryMismatch
}

public struct MCPCursorPayload: Equatable, Sendable {
  public let source: MCPSource
  public let queryHash: Data
  public let snapshotTimeMicros: Int64
  public let issuedAtMicros: Int64
  public let policyVersion: Int
  public let lastTimestampMicros: Int64?
  public let lastKeyHash: Data

  public var snapshotTime: Date {
    Date(timeIntervalSince1970: Double(snapshotTimeMicros) / 1_000_000.0)
  }

  public var issuedAt: Date {
    Date(timeIntervalSince1970: Double(issuedAtMicros) / 1_000_000.0)
  }
}

public enum MCPRecordKeyMatch: Equatable, Sendable {
  case exact(String)
  case sha256Digest(Data)

  public func matches(_ candidateKey: String) -> Bool {
    switch self {
    case .exact(let raw):
      return candidateKey == raw
    case .sha256Digest(let expectedDigest):
      return Data(SHA256.hash(data: Data(candidateKey.utf8))) == expectedDigest
    }
  }
}

public struct MCPDecodedItemID: Equatable, Sendable {
  public let source: MCPSource
  public let keyMatch: MCPRecordKeyMatch
  public let policyVersion: Int
  public let issuedAt: Date
}

public struct MCPTokenCodec: Sendable {
  public static let cursorTTLSeconds: TimeInterval = 300
  public static let itemIDTTLSeconds: TimeInterval = 900

  private static let cursorAAD = Data("mr-cursor-v1".utf8)
  private static let itemIDAAD = Data("mr-itemid-v1".utf8)
  private static let maxClockSkewSeconds: TimeInterval = 15
  private static let maxDirectKeyBytes = 58

  private var localReadGeneration: UUID?
  private let key: SymmetricKey
  private let now: @Sendable () -> Date

  public init(
    key: SymmetricKey = SymmetricKey(size: .bits256),
    now: @escaping @Sendable () -> Date = Date.init
  ) {
    self.key = key
    self.now = now
  }

  // MARK: - Helpers

  public static func timestampMicros(_ date: Date) -> Int64 {
    Int64((date.timeIntervalSince1970 * 1_000_000.0).rounded())
  }

  public static func queryHash(for query: String?) -> Data {
    let normalized = (query ?? "").precomposedStringWithCanonicalMapping
    let digest = SHA256.hash(data: Data("q|\(normalized)".utf8))
    return Data(digest.prefix(16))
  }

  public static func keyHash(for rawRecordKey: String) -> Data {
    let digest = SHA256.hash(data: Data(rawRecordKey.utf8))
    return Data(digest.prefix(16))
  }

  public static func callerFingerprintHash(for caller: MCPCallerKind) -> Data {
    let digest = SHA256.hash(data: Data(caller.fingerprint.utf8))
    return Data(digest.prefix(16))
  }

  // Bind legacy IDs and cursors to this assistant’s local grant. Revoking and
  // re-allowing a source cannot revive an ID or disturb another connection.
  func bound(to policy: MCPPolicySnapshot, for caller: MCPCallerKind) -> Self {
    var codec = self
    codec.localReadGeneration = policy.readGeneration(for: caller)
    return codec
  }

  private func callerHash(_ caller: MCPCallerKind) -> Data {
    guard let generation = localReadGeneration else {
      return Self.callerFingerprintHash(for: caller)
    }
    let input = "local-read|\(caller.fingerprint)|\(generation.uuidString)"
    return Data(SHA256.hash(data: Data(input.utf8)).prefix(16))
  }

  private static func sourceByte(_ source: MCPSource) -> UInt8 {
    switch source {
    case .messages: return 0
    case .photos: return 1
    case .notes: return 2
    case .voiceMemos: return 3
    case .contacts: return 4
    case .immich: return 5
    case .safari: return 6
    case .callHistory: return 7
    case .whatsapp: return 8
    case .mail: return 9
    case .podcasts: return 10
    case .books: return 11
    case .folders: return 12
    }
  }

  private static func source(fromByte byte: UInt8) -> MCPSource? {
    switch byte {
    case 0: return .messages
    case 1: return .photos
    case 2: return .notes
    case 3: return .voiceMemos
    case 4: return .contacts
    case 5: return .immich
    case 6: return .safari
    case 7: return .callHistory
    case 8: return .whatsapp
    case 9: return .mail
    case 10: return .podcasts
    case 11: return .books
    case 12: return .folders
    default: return nil
    }
  }
}

// MARK: - Cursors (TTL 300s, 16..512 chars)

extension MCPTokenCodec {
  public func encodeCursor(
    source: MCPSource,
    query: String?,
    snapshotTime: Date,
    caller: MCPCallerKind,
    policyVersion: Int,
    lastTimestampMicros: Int64?,
    lastKey: String
  ) throws -> String {
    let issuedAt = now()
    var plaintext = Data()
    plaintext.reserveCapacity(80)

    plaintext.append(1)  // version
    plaintext.append(Self.sourceByte(source))
    plaintext.append(Self.queryHash(for: query))  // 16 bytes
    plaintext.append(callerHash(caller))  // 16 bytes
    guard let revision = UInt32(exactly: policyVersion), revision > 0 else {
      throw MCPTokenError.malformed
    }
    appendBigEndian(revision, to: &plaintext)
    appendBigEndian(Self.timestampMicros(snapshotTime), to: &plaintext)
    appendBigEndian(Self.timestampMicros(issuedAt), to: &plaintext)
    if let lastTimestampMicros {
      plaintext.append(1)
      appendBigEndian(lastTimestampMicros, to: &plaintext)
    } else {
      plaintext.append(0)
    }
    plaintext.append(Self.keyHash(for: lastKey))  // 16 bytes

    let sealed = try AES.GCM.seal(plaintext, using: key, authenticating: Self.cursorAAD)
    guard let combined = sealed.combined else {
      throw MCPTokenError.malformed
    }
    let token = Self.base64URLEncode(combined)
    guard token.count >= 16, token.count <= 512 else {
      throw MCPTokenError.malformed
    }
    return token
  }

  public func decodeCursor(
    _ token: String,
    expectedSource: MCPSource,
    expectedQuery: String?,
    expectedCaller: MCPCallerKind,
    expectedPolicyVersion: Int
  ) throws -> MCPCursorPayload {
    guard token.count >= 16, token.count <= 512,
      let combined = Self.base64URLDecode(token)
    else {
      throw MCPTokenError.malformed
    }

    let plaintext: Data
    do {
      let box = try AES.GCM.SealedBox(combined: combined)
      plaintext = try AES.GCM.open(box, using: key, authenticating: Self.cursorAAD)
    } catch {
      throw MCPTokenError.decryptionFailed
    }

    var cursor = DataCursor(data: plaintext)
    guard let version = cursor.readUInt8(), version == 1,
      let srcByte = cursor.readUInt8(), let source = Self.source(fromByte: srcByte),
      let queryHash = cursor.readBytes(16),
      let callerHash = cursor.readBytes(16),
      let policyVerRaw = cursor.readUInt32(),
      let snapshotMicros = cursor.readInt64(),
      let issuedMicros = cursor.readInt64(),
      let hasLastTs = cursor.readUInt8(), hasLastTs == 0 || hasLastTs == 1
    else {
      throw MCPTokenError.malformed
    }

    let lastTimestampMicros: Int64?
    if hasLastTs == 1 {
      guard let ts = cursor.readInt64() else { throw MCPTokenError.malformed }
      lastTimestampMicros = ts
    } else {
      lastTimestampMicros = nil
    }

    guard let lastKeyHash = cursor.readBytes(16), cursor.isAtEnd else {
      throw MCPTokenError.malformed
    }

    let payload = MCPCursorPayload(
      source: source,
      queryHash: queryHash,
      snapshotTimeMicros: snapshotMicros,
      issuedAtMicros: issuedMicros,
      policyVersion: Int(policyVerRaw),
      lastTimestampMicros: lastTimestampMicros,
      lastKeyHash: lastKeyHash
    )

    guard payload.source == expectedSource else {
      throw MCPTokenError.sourceMismatch
    }
    guard callerHash == self.callerHash(expectedCaller) else {
      throw MCPTokenError.callerMismatch
    }
    guard payload.queryHash == Self.queryHash(for: expectedQuery) else {
      throw MCPTokenError.queryMismatch
    }
    guard payload.policyVersion == expectedPolicyVersion else {
      throw MCPTokenError.policyVersionMismatch
    }

    let age = now().timeIntervalSince(payload.issuedAt)
    if age >= Self.cursorTTLSeconds || age < -Self.maxClockSkewSeconds {
      throw MCPTokenError.expired
    }

    return payload
  }
}

// MARK: - Scoped Opaque Item IDs (TTL 900s, 22..160 chars)

extension MCPTokenCodec {
  public func encodeItemID(
    source: MCPSource,
    rawRecordKey: String,
    caller: MCPCallerKind,
    policyVersion: Int
  ) throws -> String {
    let issuedAt = now()
    var plaintext = Data()
    plaintext.reserveCapacity(92)

    plaintext.append(1)  // version
    plaintext.append(Self.sourceByte(source))
    plaintext.append(callerHash(caller))  // 16 bytes
    guard let revision = UInt32(exactly: policyVersion), revision > 0 else {
      throw MCPTokenError.malformed
    }
    appendBigEndian(revision, to: &plaintext)
    appendBigEndian(Self.timestampMicros(issuedAt), to: &plaintext)

    let rawBytes = Data(rawRecordKey.utf8)
    if rawBytes.count <= Self.maxDirectKeyBytes {
      plaintext.append(0)  // direct mode
      plaintext.append(UInt8(rawBytes.count))
      plaintext.append(rawBytes)
    } else {
      plaintext.append(1)  // full SHA-256 digest mode
      plaintext.append(Data(SHA256.hash(data: rawBytes)))
    }

    let sealed = try AES.GCM.seal(plaintext, using: key, authenticating: Self.itemIDAAD)
    guard let combined = sealed.combined else {
      throw MCPTokenError.malformed
    }
    let token = Self.base64URLEncode(combined)
    guard token.count >= 22, token.count <= 160 else {
      throw MCPTokenError.malformed
    }
    return token
  }

  public func decodeItemID(
    _ token: String,
    expectedSource: MCPSource,
    expectedCaller: MCPCallerKind,
    expectedPolicyVersion: Int
  ) throws -> MCPDecodedItemID {
    guard token.count >= 22, token.count <= 160,
      let combined = Self.base64URLDecode(token)
    else {
      throw MCPTokenError.malformed
    }

    let plaintext: Data
    do {
      let box = try AES.GCM.SealedBox(combined: combined)
      plaintext = try AES.GCM.open(box, using: key, authenticating: Self.itemIDAAD)
    } catch {
      throw MCPTokenError.decryptionFailed
    }

    var cursor = DataCursor(data: plaintext)
    guard let version = cursor.readUInt8(), version == 1,
      let srcByte = cursor.readUInt8(), let source = Self.source(fromByte: srcByte),
      let callerHash = cursor.readBytes(16),
      let policyVerRaw = cursor.readUInt32(),
      let issuedMicros = cursor.readInt64(),
      let mode = cursor.readUInt8()
    else {
      throw MCPTokenError.malformed
    }

    let keyMatch: MCPRecordKeyMatch
    switch mode {
    case 0:
      guard let len = cursor.readUInt8(),
        let keyBytes = cursor.readBytes(Int(len)),
        cursor.isAtEnd,
        let keyString = String(data: keyBytes, encoding: .utf8)
      else {
        throw MCPTokenError.malformed
      }
      keyMatch = .exact(keyString)
    case 1:
      guard let digest = cursor.readBytes(32), cursor.isAtEnd else {
        throw MCPTokenError.malformed
      }
      keyMatch = .sha256Digest(digest)
    default:
      throw MCPTokenError.malformed
    }

    guard source == expectedSource else {
      throw MCPTokenError.sourceMismatch
    }
    guard callerHash == self.callerHash(expectedCaller) else {
      throw MCPTokenError.callerMismatch
    }
    guard Int(policyVerRaw) == expectedPolicyVersion else {
      throw MCPTokenError.policyVersionMismatch
    }

    let issuedAt = Date(timeIntervalSince1970: Double(issuedMicros) / 1_000_000.0)
    let age = now().timeIntervalSince(issuedAt)
    if age >= Self.itemIDTTLSeconds || age < -Self.maxClockSkewSeconds {
      throw MCPTokenError.expired
    }

    return MCPDecodedItemID(
      source: source,
      keyMatch: keyMatch,
      policyVersion: Int(policyVerRaw),
      issuedAt: issuedAt
    )
  }
}

// MARK: - URL-Safe Unpadded Base64 & Binary Helpers

extension MCPTokenCodec {
  public static func base64URLEncode(_ data: Data) -> String {
    data.base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  public static func base64URLDecode(_ string: String) -> Data? {
    guard !string.isEmpty else { return nil }
    for scalar in string.unicodeScalars {
      let valid =
        (scalar.value >= 65 && scalar.value <= 90)  // A-Z
        || (scalar.value >= 97 && scalar.value <= 122)  // a-z
        || (scalar.value >= 48 && scalar.value <= 57)  // 0-9
        || scalar.value == 45  // -
        || scalar.value == 95  // _
      if !valid { return nil }
    }
    var base64 =
      string
      .replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
    let remainder = base64.count % 4
    if remainder == 1 { return nil }
    if remainder > 0 {
      base64.append(String(repeating: "=", count: 4 - remainder))
    }
    guard let decoded = Data(base64Encoded: base64) else { return nil }
    // Reject non-canonical trailing padding bits in base64url strings.
    guard base64URLEncode(decoded) == string else { return nil }
    return decoded
  }

  private func appendBigEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
    var big = value.bigEndian
    withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
  }
}

private struct DataCursor {
  private let data: Data
  private var offset: Int = 0

  init(data: Data) {
    self.data = data
  }

  var isAtEnd: Bool {
    offset == data.count
  }

  mutating func readUInt8() -> UInt8? {
    guard offset < data.count else { return nil }
    let byte = data[data.startIndex + offset]
    offset += 1
    return byte
  }

  mutating func readUInt32() -> UInt32? {
    guard let bytes = readBytes(4) else { return nil }
    var value: UInt32 = 0
    for b in bytes { value = (value << 8) | UInt32(b) }
    return value
  }

  mutating func readInt64() -> Int64? {
    guard let bytes = readBytes(8) else { return nil }
    var value: UInt64 = 0
    for b in bytes { value = (value << 8) | UInt64(b) }
    return Int64(bitPattern: value)
  }

  mutating func readBytes(_ count: Int) -> Data? {
    guard count >= 0, offset + count <= data.count else { return nil }
    let start = data.startIndex + offset
    let slice = data[start..<(start + count)]
    offset += count
    return Data(slice)
  }
}
