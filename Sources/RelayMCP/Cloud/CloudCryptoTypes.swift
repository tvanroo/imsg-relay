import CryptoKit
import Foundation
import RelayReadModel

public struct CloudPlan: RawRepresentable, Codable, Hashable, Sendable {
  public static let standardMonthly = CloudPlan(rawValue: "standard_monthly")
  public static let standardYearly = CloudPlan(rawValue: "standard_yearly")

  public let rawValue: String

  public init(rawValue: String) {
    self.rawValue = rawValue
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    self.rawValue = try container.decode(String.self)
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(rawValue)
  }
}

public enum CloudEntitlementState: String, Codable, Equatable, Hashable, Sendable {
  case pending
  case active
  case grace
  case paused
  case canceled
  case disputed
  case refunded
  case failed

  public var allowsBridgeExecution: Bool {
    self == .active || self == .grace
  }
}

public enum Base64URLCodec {
  public static func encode(_ data: Data) -> String {
    data.base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  public static func decode(_ string: String) -> Data? {
    guard !string.isEmpty, string.utf8.allSatisfy(isBase64URLByte) else {
      return nil
    }
    let remainder = string.count % 4
    guard remainder != 1 else { return nil }

    var padded =
      string
      .replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
    if remainder > 0 {
      padded.append(String(repeating: "=", count: 4 - remainder))
    }
    return Data(base64Encoded: padded)
  }

  private static func isBase64URLByte(_ byte: UInt8) -> Bool {
    (byte >= 0x41 && byte <= 0x5A)
      || (byte >= 0x61 && byte <= 0x7A)
      || (byte >= 0x30 && byte <= 0x39)
      || byte == 0x2D
      || byte == 0x5F
  }
}

/// RFC 7638 OKP Ed25519 JWK and SHA-256 thumbprint (`jkt`).
public struct Ed25519JWK: Codable, Equatable, Sendable {
  public let crv: String
  public let kty: String
  public let x: String

  public init(publicKey: Curve25519.Signing.PublicKey) {
    self.crv = "Ed25519"
    self.kty = "OKP"
    self.x = Base64URLCodec.encode(publicKey.rawRepresentation)
  }

  public init(x: String) throws {
    guard let decoded = Base64URLCodec.decode(x), decoded.count == 32 else {
      throw DeviceIdentityError.invalidPublicKey
    }
    _ = try Curve25519.Signing.PublicKey(rawRepresentation: decoded)
    self.crv = "Ed25519"
    self.kty = "OKP"
    self.x = x
  }

  /// Canonical RFC 7638 JSON with lexicographical keys (`crv`, `kty`, `x`) and no whitespace.
  public var canonicalJSON: String {
    #"{"crv":"\#(crv)","kty":"\#(kty)","x":"\#(x)"}"#
  }

  /// RFC 7638 SHA-256 JWK thumbprint (`jkt`), unpadded base64url.
  public var jktThumbprint: String {
    let digest = SHA256.hash(data: Data(canonicalJSON.utf8))
    return Base64URLCodec.encode(Data(digest))
  }

  public func publicKey() throws -> Curve25519.Signing.PublicKey {
    guard crv == "Ed25519", kty == "OKP", let raw = Base64URLCodec.decode(x), raw.count == 32 else {
      throw DeviceIdentityError.invalidPublicKey
    }
    return try Curve25519.Signing.PublicKey(rawRepresentation: raw)
  }
}

public struct MacProofHeader: Codable, Equatable, Sendable {
  public let alg: String
  public let typ: String
  public let kid: String

  public init(alg: String = "EdDSA", typ: String = "mr-device+jwt", kid: String) {
    self.alg = alg
    self.typ = typ
    self.kid = kid
  }
}

public struct MacProofClaims: Codable, Equatable, Sendable {
  public let iss: String
  public let sub: String
  public let aud: String
  public let iat: Int64
  public let exp: Int64
  public let jti: String
  public let method: String
  public let path: String
  public let bodySha256: String

  public init(
    iss: String,
    sub: String,
    aud: String,
    iat: Int64,
    exp: Int64,
    jti: String,
    method: String,
    path: String,
    bodySha256: String
  ) {
    self.iss = iss
    self.sub = sub
    self.aud = aud
    self.iat = iat
    self.exp = exp
    self.jti = jti
    self.method = method
    self.path = path
    self.bodySha256 = bodySha256
  }
}

public struct CloudPairingAuditEntry: Codable, Equatable, Sendable, Identifiable {
  public let id: String
  static let codeMask = "••••"
  public let pairCode: String
  public let clientId: String
  public let origin: String
  public let sources: [MCPSource]
  public let pairedAtEpoch: Int64
  public var revokedAtEpoch: Int64?

  public init(
    id: String,
    pairCode: String,
    clientId: String,
    origin: String,
    sources: [MCPSource],
    pairedAtEpoch: Int64,
    revokedAtEpoch: Int64? = nil
  ) {
    self.id = id
    self.pairCode = Self.codeMask
    self.clientId = clientId
    self.origin = origin
    self.sources = sources
    self.pairedAtEpoch = pairedAtEpoch
    self.revokedAtEpoch = revokedAtEpoch
  }

  public init(from decoder: Decoder) throws {
    let fields = try decoder.container(keyedBy: CodingKeys.self)
    try self.init(
      id: fields.decode(String.self, forKey: .id),
      pairCode: Self.codeMask,
      clientId: fields.decode(String.self, forKey: .clientId),
      origin: fields.decode(String.self, forKey: .origin),
      sources: fields.decode([MCPSource].self, forKey: .sources),
      pairedAtEpoch: fields.decode(Int64.self, forKey: .pairedAtEpoch),
      revokedAtEpoch: fields.decodeIfPresent(Int64.self, forKey: .revokedAtEpoch))
  }
}

public struct CloudStateSnapshot: Codable, Equatable, Sendable {
  public var deviceId: String?
  public var selectedSlot: Int?
  public var maskedCode: String?
  public var plan: CloudPlan?
  public var entitlementState: CloudEntitlementState?
  public var graceEndEpoch: Int64?
  public var periodEndEpoch: Int64?
  public var trialExpiresAtEpoch: Int64?
  public var trialEndPending = false
  public var cachedEntitlementJWT: String?
  public var keepAwakeOnAC: Bool
  public var cloudBridgeEnabled: Bool
  public var serverEpoch: Int
  public var pairingAuditLog: [CloudPairingAuditEntry]

  public static let empty = CloudStateSnapshot()

  public init(
    deviceId: String? = nil,
    selectedSlot: Int? = nil,
    maskedCode: String? = nil,
    plan: CloudPlan? = nil,
    entitlementState: CloudEntitlementState? = nil,
    graceEndEpoch: Int64? = nil,
    periodEndEpoch: Int64? = nil,
    trialExpiresAtEpoch: Int64? = nil,
    cachedEntitlementJWT: String? = nil,
    keepAwakeOnAC: Bool = false,
    cloudBridgeEnabled: Bool = false,
    serverEpoch: Int = 0,
    pairingAuditLog: [CloudPairingAuditEntry] = []
  ) {
    self.deviceId = deviceId
    if let selectedSlot, (1...3).contains(selectedSlot) {
      self.selectedSlot = selectedSlot
    } else {
      self.selectedSlot = nil
    }
    self.maskedCode = Self.redactIfLicenseCode(maskedCode)
    self.plan = plan
    self.entitlementState = entitlementState
    self.graceEndEpoch = graceEndEpoch
    self.periodEndEpoch = periodEndEpoch
    self.trialExpiresAtEpoch = trialExpiresAtEpoch
    self.cachedEntitlementJWT = cachedEntitlementJWT
    self.keepAwakeOnAC = keepAwakeOnAC
    self.cloudBridgeEnabled = cloudBridgeEnabled
    self.serverEpoch = max(0, serverEpoch)
    self.pairingAuditLog = pairingAuditLog
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let slot = try container.decodeIfPresent(Int.self, forKey: .selectedSlot)
    if let slot, !(1...3).contains(slot) {
      throw DecodingError.dataCorruptedError(
        forKey: .selectedSlot,
        in: container,
        debugDescription: "selectedSlot must be in 1...3"
      )
    }
    let epoch = try container.decodeIfPresent(Int.self, forKey: .serverEpoch) ?? 0
    guard epoch >= 0 else {
      throw DecodingError.dataCorruptedError(
        forKey: .serverEpoch,
        in: container,
        debugDescription: "serverEpoch must be >= 0"
      )
    }

    self.deviceId = try container.decodeIfPresent(String.self, forKey: .deviceId)
    self.selectedSlot = slot
    self.maskedCode = Self.redactIfLicenseCode(
      try container.decodeIfPresent(String.self, forKey: .maskedCode)
    )
    self.plan = try container.decodeIfPresent(CloudPlan.self, forKey: .plan)
    self.entitlementState = try container.decodeIfPresent(
      CloudEntitlementState.self,
      forKey: .entitlementState
    )
    self.graceEndEpoch = try container.decodeIfPresent(Int64.self, forKey: .graceEndEpoch)
    self.periodEndEpoch = try container.decodeIfPresent(Int64.self, forKey: .periodEndEpoch)
    self.trialExpiresAtEpoch = try container.decodeIfPresent(
      Int64.self,
      forKey: .trialExpiresAtEpoch
    )
    self.trialEndPending =
      try container.decodeIfPresent(Bool.self, forKey: .trialEndPending) ?? false
    self.cachedEntitlementJWT = try container.decodeIfPresent(
      String.self,
      forKey: .cachedEntitlementJWT
    )
    self.keepAwakeOnAC = try container.decodeIfPresent(Bool.self, forKey: .keepAwakeOnAC) ?? false
    self.cloudBridgeEnabled =
      try container.decodeIfPresent(Bool.self, forKey: .cloudBridgeEnabled) ?? false
    self.serverEpoch = epoch
    self.pairingAuditLog =
      try container.decodeIfPresent([CloudPairingAuditEntry].self, forKey: .pairingAuditLog) ?? []
  }

  public mutating func setLicenseCode(_ code: CrockfordLicenseCode) {
    self.maskedCode = code.masked
  }

  static func redactIfLicenseCode(_ value: String?) -> String? {
    guard let value else { return nil }
    if let parsed = try? CrockfordLicenseCode(parsing: value) {
      return parsed.masked
    }
    return value
  }
}
