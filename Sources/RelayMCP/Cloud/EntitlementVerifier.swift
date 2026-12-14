import CryptoKit
import Foundation
import RelayCore

public enum EntitlementVerificationError: Error, Equatable, Sendable, LocalizedError {
  case malformedToken
  case unsupportedAlgorithm(String)
  case unsupportedType(String?)
  case unsupportedCriticalHeaders
  case unknownKeyID(String)
  case invalidSignature
  case invalidHeader(String)
  case invalidClaims(String)
  case audienceMismatch(String)
  case issuerMismatch(String)
  case lifetimeExceeded(Int64)
  case notYetValid
  case issuedInFuture
  case expired
  case thumbprintMismatch
  case deviceMismatch(String)

  public var errorDescription: String? {
    switch self {
    case .malformedToken:
      return "Entitlement token is not a valid compact JWS."
    case .unsupportedAlgorithm(let alg):
      return "Unsupported entitlement JWS algorithm '\(alg)'."
    case .unsupportedType(let typ):
      return "Unsupported entitlement JWS type '\(typ ?? "<missing>")'."
    case .unsupportedCriticalHeaders:
      return "Entitlement JWS contains unsupported critical headers."
    case .unknownKeyID(let kid):
      return "Entitlement JWS key ID '\(kid)' is not in the pinned trust set."
    case .invalidSignature:
      return "Entitlement JWS Ed25519 signature verification failed."
    case .invalidHeader(let reason):
      return "Invalid entitlement JWS header: \(reason)"
    case .invalidClaims(let reason):
      return "Invalid entitlement JWS claims: \(reason)"
    case .audienceMismatch(let aud):
      return "Entitlement JWS audience '\(aud)' does not match expected app."
    case .issuerMismatch(let iss):
      return "Entitlement JWS issuer '\(iss)' does not match expected origin."
    case .lifetimeExceeded(let span):
      return "Entitlement JWS offline lifetime \(span)s exceeds 864000s maximum."
    case .notYetValid:
      return "Entitlement JWS is not yet valid ('nbf')."
    case .issuedInFuture:
      return "Entitlement JWS 'iat' is too far in the future."
    case .expired:
      return "Entitlement JWS or grace deadline has expired."
    case .thumbprintMismatch:
      return "Entitlement JWS 'cnf.jkt' does not match device key thumbprint."
    case .deviceMismatch(let deviceId):
      return "Entitlement JWS 'device_id' ('\(deviceId)') does not match this Mac."
    }
  }
}

public enum EntitlementVerificationStatus: String, Equatable, Sendable {
  case active
  case grace
  case inactive

  public var isEntitled: Bool {
    self == .active || self == .grace
  }
}

/// Verified offline entitlement claim summary.
/// Strictly for local display and UI gating readiness — never grants remote OAuth bearer authority.
public struct VerifiedEntitlement: Equatable, Sendable {
  public let status: EntitlementVerificationStatus
  public let licenseId: String
  public let deviceId: String
  public let epoch: Int
  public let plan: CloudPlan
  public let state: CloudEntitlementState
  public let effectiveExpiresAt: Date
  public let issuer: String
  public let jti: String
  public let issuedAt: Date

  public var isEntitled: Bool {
    status.isEntitled
  }
}

public struct EntitlementConfirmationClaim: Codable, Equatable, Sendable {
  public let jkt: String

  public init(jkt: String) {
    self.jkt = jkt
  }
}

public struct EntitlementTokenHeader: Codable, Equatable, Sendable {
  public let alg: String
  public let typ: String?
  public let kid: String
  public let crit: [String]?

  public init(
    alg: String = "EdDSA", typ: String? = "mr-entitlement+jwt", kid: String, crit: [String]? = nil
  ) {
    self.alg = alg
    self.typ = typ
    self.kid = kid
    self.crit = crit
  }
}

public struct EntitlementTokenClaims: Codable, Equatable, Sendable {
  public let iss: String
  public let aud: String
  public let sub: String
  public let deviceId: String
  public let cnf: EntitlementConfirmationClaim
  public let epoch: Int
  public let plan: CloudPlan
  public let state: CloudEntitlementState
  public let iat: Int64
  public let nbf: Int64
  public let exp: Int64
  public let jti: String
  public let graceEnd: Int64?

  enum CodingKeys: String, CodingKey {
    case iss
    case aud
    case sub
    case deviceId = "device_id"
    case cnf
    case epoch
    case plan
    case state
    case iat
    case nbf
    case exp
    case jti
    case graceEnd = "grace_end"
  }

  public init(
    iss: String,
    aud: String = RelayCorePaths.appBundleIdentifier,
    sub: String,
    deviceId: String,
    cnf: EntitlementConfirmationClaim,
    epoch: Int,
    plan: CloudPlan,
    state: CloudEntitlementState,
    iat: Int64,
    nbf: Int64,
    exp: Int64,
    jti: String,
    graceEnd: Int64? = nil
  ) {
    self.iss = iss
    self.aud = aud
    self.sub = sub
    self.deviceId = deviceId
    self.cnf = cnf
    self.epoch = epoch
    self.plan = plan
    self.state = state
    self.iat = iat
    self.nbf = nbf
    self.exp = exp
    self.jti = jti
    self.graceEnd = graceEnd
  }
}

/// Cryptographically verifies signed offline entitlement JWS (`mr-entitlement+jwt`)
/// against pinned Ed25519 issuer keys and the local device JWK thumbprint.
public struct EntitlementVerifier: Sendable {
  public static let expectedType = "mr-entitlement+jwt"
  public static let expectedAlgorithm = "EdDSA"
  public static let maxOfflineLifetimeSeconds: Int64 = 864_000
  public static let maxClockSkewSeconds: TimeInterval = 60

  public let pinnedKeysByKID: [String: Curve25519.Signing.PublicKey]
  public let expectedAudience: String
  public let expectedIssuer: String?
  public let clockSkewTolerance: TimeInterval

  public init(
    pinnedKeysByKID: [String: Curve25519.Signing.PublicKey],
    expectedAudience: String = RelayCorePaths.appBundleIdentifier,
    expectedIssuer: String? = nil,
    clockSkewTolerance: TimeInterval = 60
  ) {
    self.pinnedKeysByKID = pinnedKeysByKID
    self.expectedAudience = expectedAudience
    self.expectedIssuer = expectedIssuer
    self.clockSkewTolerance = min(max(0, clockSkewTolerance), Self.maxClockSkewSeconds)
  }

  public func verify(
    _ token: String,
    expectedThumbprint: String,
    expectedDeviceId: String? = nil,
    knownGraceEnd: Date? = nil,
    now: Date = Date()
  ) throws -> VerifiedEntitlement {
    let parts = token.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 3 else {
      throw EntitlementVerificationError.malformedToken
    }

    guard
      let headerData = Base64URLCodec.decode(String(parts[0])),
      let payloadData = Base64URLCodec.decode(String(parts[1])),
      let signatureData = Base64URLCodec.decode(String(parts[2])),
      signatureData.count == 64
    else {
      throw EntitlementVerificationError.malformedToken
    }

    let header = try decodeHeader(headerData)
    guard header.alg == Self.expectedAlgorithm else {
      throw EntitlementVerificationError.unsupportedAlgorithm(header.alg)
    }
    guard header.typ == Self.expectedType else {
      throw EntitlementVerificationError.unsupportedType(header.typ)
    }
    if let crit = header.crit, !crit.isEmpty {
      throw EntitlementVerificationError.unsupportedCriticalHeaders
    }
    guard !header.kid.isEmpty, let publicKey = pinnedKeysByKID[header.kid] else {
      throw EntitlementVerificationError.unknownKeyID(header.kid)
    }

    let signingInput = Data("\(parts[0]).\(parts[1])".utf8)
    guard publicKey.isValidSignature(signatureData, for: signingInput) else {
      throw EntitlementVerificationError.invalidSignature
    }

    let claims = try decodeClaims(payloadData)
    return try validateClaims(
      claims,
      expectedThumbprint: expectedThumbprint,
      expectedDeviceId: expectedDeviceId,
      knownGraceEnd: knownGraceEnd,
      now: now
    )
  }

  /// Signs a compact `mr-entitlement+jwt` token with the provided issuer key (for local mock/preview doubles).
  public static func sign(
    claims: EntitlementTokenClaims,
    kid: String,
    privateKey: Curve25519.Signing.PrivateKey
  ) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let header = EntitlementTokenHeader(kid: kid)
    let headerB64 = Base64URLCodec.encode(try encoder.encode(header))
    let payloadB64 = Base64URLCodec.encode(try encoder.encode(claims))
    let signingInput = "\(headerB64).\(payloadB64)"
    let signature = try privateKey.signature(for: Data(signingInput.utf8))
    return "\(signingInput).\(Base64URLCodec.encode(signature))"
  }

  private func decodeHeader(_ data: Data) throws -> EntitlementTokenHeader {
    do {
      return try JSONDecoder().decode(EntitlementTokenHeader.self, from: data)
    } catch {
      throw EntitlementVerificationError.invalidHeader(error.localizedDescription)
    }
  }

  private func decodeClaims(_ data: Data) throws -> EntitlementTokenClaims {
    do {
      return try JSONDecoder().decode(EntitlementTokenClaims.self, from: data)
    } catch {
      throw EntitlementVerificationError.invalidClaims(error.localizedDescription)
    }
  }

  private func validateClaims(
    _ claims: EntitlementTokenClaims,
    expectedThumbprint: String,
    expectedDeviceId: String?,
    knownGraceEnd: Date?,
    now: Date
  ) throws -> VerifiedEntitlement {
    guard !claims.iss.isEmpty, !claims.sub.isEmpty, !claims.deviceId.isEmpty, !claims.jti.isEmpty
    else {
      throw EntitlementVerificationError.invalidClaims("Required string claims must be non-empty.")
    }
    guard claims.epoch >= 0 else {
      throw EntitlementVerificationError.invalidClaims("Epoch must be >= 0.")
    }
    guard claims.aud == expectedAudience else {
      throw EntitlementVerificationError.audienceMismatch(claims.aud)
    }
    if let expectedIssuer, claims.iss != expectedIssuer {
      throw EntitlementVerificationError.issuerMismatch(claims.iss)
    }
    if let expectedDeviceId, claims.deviceId != expectedDeviceId {
      throw EntitlementVerificationError.deviceMismatch(claims.deviceId)
    }
    guard Self.constantTimeEqual(claims.cnf.jkt, expectedThumbprint) else {
      throw EntitlementVerificationError.thumbprintMismatch
    }

    guard claims.exp > claims.iat else {
      throw EntitlementVerificationError.invalidClaims("'exp' must be greater than 'iat'.")
    }
    let lifetime = claims.exp - claims.iat
    guard lifetime <= Self.maxOfflineLifetimeSeconds else {
      throw EntitlementVerificationError.lifetimeExceeded(lifetime)
    }
    guard claims.nbf <= claims.exp else {
      throw EntitlementVerificationError.invalidClaims("'nbf' must be <= 'exp'.")
    }

    let skew = Int64(clockSkewTolerance.rounded())
    let nowEpoch = Int64(now.timeIntervalSince1970.rounded(.down))
    guard claims.iat <= nowEpoch + skew else {
      throw EntitlementVerificationError.issuedInFuture
    }
    guard nowEpoch + skew >= claims.nbf else {
      throw EntitlementVerificationError.notYetValid
    }

    var effectiveExpDate = Date(timeIntervalSince1970: TimeInterval(claims.exp))
    if let claimGraceEnd = claims.graceEnd {
      effectiveExpDate = min(
        effectiveExpDate, Date(timeIntervalSince1970: TimeInterval(claimGraceEnd)))
    }
    if let knownGraceEnd {
      effectiveExpDate = min(effectiveExpDate, knownGraceEnd)
    }

    let effectiveExpEpoch = Int64(effectiveExpDate.timeIntervalSince1970.rounded(.down))
    guard nowEpoch - skew < effectiveExpEpoch else {
      throw EntitlementVerificationError.expired
    }

    let status: EntitlementVerificationStatus
    switch claims.state {
    case .active:
      status = .active
    case .grace:
      status = .grace
    case .pending, .paused, .canceled, .disputed, .refunded, .failed:
      status = .inactive
    }

    return VerifiedEntitlement(
      status: status,
      licenseId: claims.sub,
      deviceId: claims.deviceId,
      epoch: claims.epoch,
      plan: claims.plan,
      state: claims.state,
      effectiveExpiresAt: effectiveExpDate,
      issuer: claims.iss,
      jti: claims.jti,
      issuedAt: Date(timeIntervalSince1970: TimeInterval(claims.iat))
    )
  }

  private static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
    let left = Array(lhs.utf8)
    let right = Array(rhs.utf8)
    guard left.count == right.count else { return false }
    var diff: UInt8 = 0
    for index in left.indices {
      diff |= left[index] ^ right[index]
    }
    return diff == 0
  }
}
