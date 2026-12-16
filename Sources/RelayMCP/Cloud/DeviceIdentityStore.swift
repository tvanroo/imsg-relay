import CryptoKit
import Foundation
import RelayCore

public enum DeviceIdentityError: Error, Equatable, Sendable, LocalizedError {
  case keychainUnavailable
  case keychainAccessDenied(Int32)
  case keychainFailure(Int32)
  case corruptPrivateKey
  case invalidPublicKey
  case invalidProofRequest(String)
  case invalidProofToken(String)
  case invalidSlot(Int)
  case invalidServerEpoch(Int)

  public var errorDescription: String? {
    switch self {
    case .keychainUnavailable:
      return "Keychain backend is unavailable on this platform."
    case .keychainAccessDenied(let status):
      return "Keychain access denied or locked (OSStatus \(status))."
    case .keychainFailure(let status):
      return "Keychain operation failed (OSStatus \(status))."
    case .corruptPrivateKey:
      return "Stored Ed25519 private key in Keychain is corrupt."
    case .invalidPublicKey:
      return "Invalid Ed25519 public key or JWK."
    case .invalidProofRequest(let reason):
      return "Invalid Mac-Proof signing parameters: \(reason)"
    case .invalidProofToken(let reason):
      return "Invalid Mac-Proof JWS: \(reason)"
    case .invalidSlot(let slot):
      return "Cloud device slot must be 1...3 (got \(slot))."
    case .invalidServerEpoch(let epoch):
      return "Server epoch must be >= 0 (got \(epoch))."
    }
  }
}

/// Manages the per-device Ed25519 Keychain identity, RFC 7638 JWK thumbprints,
/// `Mac-Proof` compact JWS signing, and atomic `cloud-state.json` persistence.
public final class DeviceIdentityStore: @unchecked Sendable {
  public static let privateKeyAccount = "device-ed25519-private-key"
  public static let maxProofTTLSeconds: Int64 = 60

  public let keychainService: String
  public let stateFileURL: URL

  private let lock = NSLock()
  private let keychainStore: KeychainGenericPasswordStore
  private let atomicWriter: AtomicConfigWriter
  private let now: @Sendable () -> Date

  private var cachedPrivateKey: Curve25519.Signing.PrivateKey?
  private var currentSnapshot: CloudStateSnapshot
  private var corruptOnLastLoad: Bool

  public init(
    keychainService: String = RelayCorePaths.cloudKeychainService,
    stateFileURL: URL = RelayCorePaths.cloudStateFile,
    backend: any KeychainBackend = SystemKeychainBackend(),
    atomicWriter: AtomicConfigWriter = AtomicConfigWriter(),
    now: @escaping @Sendable () -> Date = Date.init
  ) {
    self.keychainService = keychainService
    self.stateFileURL = stateFileURL
    self.keychainStore = KeychainGenericPasswordStore(service: keychainService, backend: backend)
    self.atomicWriter = atomicWriter
    self.now = now
    let loaded = Self.loadSnapshotFromDisk(fileURL: stateFileURL, atomicWriter: atomicWriter)
    self.currentSnapshot = loaded.snapshot
    self.corruptOnLastLoad = loaded.wasCorrupt
  }

  public var lastLoadWasCorrupt: Bool {
    lock.withLock { corruptOnLastLoad }
  }

  public func snapshot() -> CloudStateSnapshot {
    lock.withLock { currentSnapshot }
  }

  @discardableResult
  public func reloadSnapshot() -> CloudStateSnapshot {
    lock.withLock {
      let loaded = Self.loadSnapshotFromDisk(fileURL: stateFileURL, atomicWriter: atomicWriter)
      currentSnapshot = loaded.snapshot
      corruptOnLastLoad = loaded.wasCorrupt
      return currentSnapshot
    }
  }

  @discardableResult
  public func updateSnapshot(
    _ mutate: (inout CloudStateSnapshot) throws -> Void
  ) throws -> CloudStateSnapshot {
    try lock.withLock {
      let previous = currentSnapshot
      var next = previous
      try mutate(&next)

      if let slot = next.selectedSlot, !(1...3).contains(slot) {
        throw DeviceIdentityError.invalidSlot(slot)
      }
      if next.serverEpoch < 0 {
        throw DeviceIdentityError.invalidServerEpoch(next.serverEpoch)
      }
      next.maskedCode = CloudStateSnapshot.redactIfLicenseCode(next.maskedCode)

      let existing = try atomicWriter.readExisting(at: stateFileURL)
      if next == previous && existing.data != nil && !corruptOnLastLoad {
        return currentSnapshot
      }

      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
      let encoded = try encoder.encode(next)

      try atomicWriter.writeAtomically(
        encoded,
        to: stateFileURL,
        expectedPreimageSHA256: existing.sha256,
        defaultMode: 0o600,
        ownerOnly: true
      ) { tempURL in
        let verifyData = try Data(contentsOf: tempURL)
        _ = try JSONDecoder().decode(CloudStateSnapshot.self, from: verifyData)
      }

      currentSnapshot = next
      corruptOnLastLoad = false
      return next
    }
  }

  /// Loads the existing Keychain Ed25519 private key or creates one only if missing.
  /// Never deletes an existing item on read or update errors.
  public func loadOrCreatePrivateKey() throws -> Curve25519.Signing.PrivateKey {
    try lock.withLock {
      try loadOrCreatePrivateKeyLocked()
    }
  }

  /// Loads an existing Keychain Ed25519 private key without generating a new one.
  public func loadExistingPrivateKey() throws -> Curve25519.Signing.PrivateKey? {
    try lock.withLock {
      if let cachedPrivateKey {
        return cachedPrivateKey
      }
      let key = try readKeychainPrivateKeyLocked()
      cachedPrivateKey = key
      return key
    }
  }

  /// Explicit caller-initiated key deletion (e.g., user-confirmed unbind/reset).
  public func resetPrivateKey() throws {
    try lock.withLock {
      do {
        try keychainStore.deleteSecret(account: Self.privateKeyAccount)
        cachedPrivateKey = nil
      } catch let error as KeychainGenericPasswordStore.OperationError {
        throw mapKeychainError(error)
      }
    }
  }

  public func publicKey() throws -> Curve25519.Signing.PublicKey {
    try loadOrCreatePrivateKey().publicKey
  }

  public func jwk() throws -> Ed25519JWK {
    Ed25519JWK(publicKey: try publicKey())
  }

  public func jwkThumbprint() throws -> String {
    try jwk().jktThumbprint
  }

  public func signMacProof(
    sub: String,
    aud: String,
    method: String,
    path: String,
    body: Data = Data(),
    deviceId: String? = nil,
    ttlSeconds: Int64 = 60,
    jti: String = UUID().uuidString.lowercased(),
    issuedAt: Date? = nil
  ) throws -> String {
    let normalizedMethod = method.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    guard !normalizedMethod.isEmpty,
      !normalizedMethod.contains(where: { $0.isWhitespace })
    else {
      throw DeviceIdentityError.invalidProofRequest("HTTP method must be non-empty.")
    }
    guard path.hasPrefix("/"),
      !path.contains("?"),
      !path.contains("#"),
      !path.contains(where: { $0.isWhitespace || $0.isNewline })
    else {
      throw DeviceIdentityError.invalidProofRequest(
        "Canonical path must start with '/' and omit query/fragment."
      )
    }
    guard !sub.isEmpty, !aud.isEmpty else {
      throw DeviceIdentityError.invalidProofRequest("Claims 'sub' and 'aud' must be non-empty.")
    }
    guard ttlSeconds >= 1 && ttlSeconds <= Self.maxProofTTLSeconds else {
      throw DeviceIdentityError.invalidProofRequest(
        "TTL must be between 1 and \(Self.maxProofTTLSeconds) seconds."
      )
    }
    guard let parsedJTI = UUID(uuidString: jti) else {
      throw DeviceIdentityError.invalidProofRequest("'jti' must be a valid UUID.")
    }

    let (privateKey, snapshotDeviceID) = try lock.withLock {
      (try loadOrCreatePrivateKeyLocked(), currentSnapshot.deviceId)
    }
    let thumbprint = Ed25519JWK(publicKey: privateKey.publicKey).jktThumbprint
    let resolvedDeviceID = (deviceId ?? snapshotDeviceID ?? thumbprint)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !resolvedDeviceID.isEmpty else {
      throw DeviceIdentityError.invalidProofRequest("Device ID must be non-empty.")
    }

    let iatEpoch = Int64((issuedAt ?? now()).timeIntervalSince1970.rounded(.down))
    let header = MacProofHeader(kid: resolvedDeviceID)
    let claims = MacProofClaims(
      iss: resolvedDeviceID,
      sub: sub,
      aud: aud,
      iat: iatEpoch,
      exp: iatEpoch + ttlSeconds,
      jti: parsedJTI.uuidString.lowercased(),
      method: normalizedMethod,
      path: path,
      bodySha256: Self.sha256HexLowercase(body)
    )

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let headerB64 = Base64URLCodec.encode(try encoder.encode(header))
    let payloadB64 = Base64URLCodec.encode(try encoder.encode(claims))
    let signingInput = "\(headerB64).\(payloadB64)"
    let signature = try privateKey.signature(for: Data(signingInput.utf8))
    return "\(signingInput).\(Base64URLCodec.encode(signature))"
  }

  public static func sha256HexLowercase(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  private func loadOrCreatePrivateKeyLocked() throws -> Curve25519.Signing.PrivateKey {
    if let cachedPrivateKey {
      return cachedPrivateKey
    }
    if let existing = try readKeychainPrivateKeyLocked() {
      cachedPrivateKey = existing
      return existing
    }
    let created = Curve25519.Signing.PrivateKey()
    do {
      try keychainStore.saveSecret(created.rawRepresentation, account: Self.privateKeyAccount)
    } catch {
      throw mapKeychainError(error)
    }
    cachedPrivateKey = created
    return created
  }

  private func readKeychainPrivateKeyLocked() throws -> Curve25519.Signing.PrivateKey? {
    let data: Data?
    do {
      data = try keychainStore.loadSecret(account: Self.privateKeyAccount)
    } catch {
      throw mapKeychainError(error)
    }
    guard let data else { return nil }
    guard data.count == 32,
      let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: data)
    else {
      throw DeviceIdentityError.corruptPrivateKey
    }
    return key
  }

  private func mapKeychainError(
    _ error: KeychainGenericPasswordStore.OperationError
  ) -> DeviceIdentityError {
    switch error {
    case .accessDenied(let status): return .keychainAccessDenied(status)
    case .unhandledStatus(let status): return .keychainFailure(status)
    case .unsupportedPlatform: return .keychainUnavailable
    }
  }

  private static func loadSnapshotFromDisk(
    fileURL: URL,
    atomicWriter: AtomicConfigWriter
  ) -> (snapshot: CloudStateSnapshot, wasCorrupt: Bool) {
    do {
      let existing = try atomicWriter.readExisting(at: fileURL)
      guard let data = existing.data else { return (.empty, false) }
      guard !data.isEmpty else { return (.empty, true) }
      let snapshot = try JSONDecoder().decode(CloudStateSnapshot.self, from: data)
      // Older builds retained the pairing challenge in audit entries. Scrub only that
      // field, preserving unknown state keys and declining to overwrite concurrent edits.
      // The decoded model always masks the value even on a read-only volume.
      if !snapshot.pairingAuditLog.isEmpty,
        var root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
        var audit = root["pairingAuditLog"] as? [[String: Any]],
        audit.contains(where: { $0["pairCode"] as? String != CloudPairingAuditEntry.codeMask })
      {
        for i in audit.indices { audit[i]["pairCode"] = CloudPairingAuditEntry.codeMask }
        root["pairingAuditLog"] = audit
        let sanitized = try JSONSerialization.data(
          withJSONObject: root, options: [.sortedKeys, .withoutEscapingSlashes])
        try? atomicWriter.writeAtomically(
          sanitized, to: fileURL, expectedPreimageSHA256: existing.sha256, ownerOnly: true
        ) { temporary in
          let decoded = try JSONDecoder().decode(
            CloudStateSnapshot.self, from: Data(contentsOf: temporary))
          guard snapshot == decoded else { throw AtomicConfigWriterError.preimageMismatch }
        }
      }
      return (snapshot, false)
    } catch {
      return (.empty, true)
    }
  }
}

extension DeviceIdentityStore {
  public static func verifyMacProof(
    _ token: String,
    publicKey: Curve25519.Signing.PublicKey,
    expectedAudience: String? = nil,
    expectedMethod: String? = nil,
    expectedPath: String? = nil,
    expectedBody: Data? = nil,
    now: Date = Date(),
    maxClockSkewSeconds: TimeInterval = 15
  ) throws -> MacProofClaims {
    let parts = token.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 3 else {
      throw DeviceIdentityError.invalidProofToken("Expected 3 compact JWS segments.")
    }
    guard
      let headerData = Base64URLCodec.decode(String(parts[0])),
      let payloadData = Base64URLCodec.decode(String(parts[1])),
      let signatureData = Base64URLCodec.decode(String(parts[2])),
      signatureData.count == 64
    else {
      throw DeviceIdentityError.invalidProofToken("Malformed base64url segment or signature.")
    }

    let header: MacProofHeader
    do {
      header = try JSONDecoder().decode(MacProofHeader.self, from: headerData)
    } catch {
      throw DeviceIdentityError.invalidProofToken("Malformed JWS header JSON.")
    }
    guard header.alg == "EdDSA", header.typ == "mr-device+jwt", !header.kid.isEmpty else {
      throw DeviceIdentityError.invalidProofToken("Unexpected alg, typ, or kid header.")
    }

    let signingInput = Data("\(parts[0]).\(parts[1])".utf8)
    guard publicKey.isValidSignature(signatureData, for: signingInput) else {
      throw DeviceIdentityError.invalidProofToken("Ed25519 signature verification failed.")
    }

    let claims: MacProofClaims
    do {
      claims = try JSONDecoder().decode(MacProofClaims.self, from: payloadData)
    } catch {
      throw DeviceIdentityError.invalidProofToken("Malformed JWS claims JSON.")
    }
    try validateProofClaims(
      claims,
      header: header,
      expectedAudience: expectedAudience,
      expectedMethod: expectedMethod,
      expectedPath: expectedPath,
      expectedBody: expectedBody,
      now: now,
      maxClockSkewSeconds: maxClockSkewSeconds
    )
    return claims
  }

  private static func validateProofClaims(
    _ claims: MacProofClaims,
    header: MacProofHeader,
    expectedAudience: String?,
    expectedMethod: String?,
    expectedPath: String?,
    expectedBody: Data?,
    now: Date,
    maxClockSkewSeconds: TimeInterval
  ) throws {
    guard claims.iss == header.kid, !claims.sub.isEmpty, !claims.aud.isEmpty else {
      throw DeviceIdentityError.invalidProofToken("Issuer/kid mismatch or empty subject/audience.")
    }
    guard UUID(uuidString: claims.jti)?.uuidString.lowercased() == claims.jti else {
      throw DeviceIdentityError.invalidProofToken("'jti' must be a lowercase UUID.")
    }
    guard claims.exp > claims.iat, (claims.exp - claims.iat) <= maxProofTTLSeconds else {
      throw DeviceIdentityError.invalidProofToken("Proof lifetime exceeds 60 seconds.")
    }
    let skew = Int64(min(max(0, maxClockSkewSeconds), 60).rounded())
    let nowEpoch = Int64(now.timeIntervalSince1970.rounded(.down))
    guard claims.iat <= nowEpoch + skew else {
      throw DeviceIdentityError.invalidProofToken("Proof 'iat' is in the future.")
    }
    guard nowEpoch - skew < claims.exp else {
      throw DeviceIdentityError.invalidProofToken("Proof token is expired.")
    }
    if let expectedAudience, claims.aud != expectedAudience {
      throw DeviceIdentityError.invalidProofToken("Audience mismatch.")
    }
    if let expectedMethod, claims.method != expectedMethod.uppercased() {
      throw DeviceIdentityError.invalidProofToken("Method mismatch.")
    }
    guard claims.path.hasPrefix("/"), !claims.path.contains("?"), !claims.path.contains("#") else {
      throw DeviceIdentityError.invalidProofToken("Invalid proof path.")
    }
    if let expectedPath, claims.path != expectedPath {
      throw DeviceIdentityError.invalidProofToken("Path mismatch.")
    }
    if let expectedBody, claims.bodySha256 != sha256HexLowercase(expectedBody) {
      throw DeviceIdentityError.invalidProofToken("Body SHA-256 digest mismatch.")
    }
  }
}
