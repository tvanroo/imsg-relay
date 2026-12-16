import CryptoKit
import Foundation
import RelayCore
import RelayReadModel
import Testing

@testable import RelayMCP

private final class MockCloudKeychainBackend: KeychainBackend, @unchecked Sendable {
  struct Key: Hashable {
    let service: String
    let account: String
  }

  private let lock = NSLock()
  private var items: [Key: Data] = [:]
  var copyMatchingStatusOverride: Int32?
  var updateStatusOverride: Int32?
  var deleteCalls: [(service: String, account: String)] = []

  func seed(service: String, account: String, data: Data) {
    lock.withLock { items[Key(service: service, account: account)] = data }
  }

  func storedData(service: String, account: String) -> Data? {
    lock.withLock { items[Key(service: service, account: account)] }
  }

  func copyMatching(service: String, account: String, returnType: KeychainReturnType) -> (
    status: Int32, data: Data?
  ) {
    lock.withLock {
      if let override = copyMatchingStatusOverride { return (override, nil) }
      guard let data = items[Key(service: service, account: account)] else {
        return (KeychainStatus.itemNotFound, nil)
      }
      return (KeychainStatus.success, returnType == .data ? data : nil)
    }
  }

  func add(service: String, account: String, data: Data) -> Int32 {
    lock.withLock {
      let key = Key(service: service, account: account)
      guard items[key] == nil else { return -25299 }
      items[key] = data
      return KeychainStatus.success
    }
  }

  func update(service: String, account: String, data: Data) -> Int32 {
    lock.withLock {
      if let override = updateStatusOverride { return override }
      let key = Key(service: service, account: account)
      guard items[key] != nil else { return KeychainStatus.itemNotFound }
      items[key] = data
      return KeychainStatus.success
    }
  }

  func delete(service: String, account: String) -> Int32 {
    lock.withLock {
      deleteCalls.append((service: service, account: account))
      let removed = items.removeValue(forKey: Key(service: service, account: account)) != nil
      return removed ? KeychainStatus.success : KeychainStatus.itemNotFound
    }
  }
}

private final class MockPowerAssertionProvider: PowerAssertionProviding, @unchecked Sendable {
  private let lock = NSLock()
  var onACPower = false
  var shouldThrowOnAcquire = false
  private var nextID: UInt32 = 100
  private(set) var acquireCount = 0
  private(set) var activeIDs: Set<UInt32> = []

  func isOnACPower() -> Bool { lock.withLock { onACPower } }

  func acquirePreventUserIdleSystemSleep(reason: String) throws -> UInt32 {
    try lock.withLock {
      if shouldThrowOnAcquire { throw KeepAwakeError.assertionCreateFailed(-536_870_212) }
      nextID += 1
      acquireCount += 1
      activeIDs.insert(nextID)
      return nextID
    }
  }

  func releaseAssertion(id: UInt32) {
    lock.withLock { _ = activeIDs.remove(id) }
  }
}

@Suite("Crockford License Code")
struct CrockfordLicenseCodeTests {
  @Test("Normalizes lowercase, whitespace, hyphens, and O/I/L aliases across inputs")
  func normalizationAndPrefixes() throws {
    let expected = try CrockfordLicenseCode(parsing: "  mrly-o1l2-abcd-efgh-jkmn  ")
    #expect(expected.canonical == "MRLY-0112-ABCD-EFGH-JKMN")
    #expect(expected.normalizedSymbols == "0112ABCDEFGHJKMN")
    #expect(CrockfordLicenseCode.isCanonical(expected.canonical))
    for variant in ["mrlyo1l2abcdefghjkmn", "0iL2-AbCd-EfGh-JkMn", "O1I2ABCDEFGHJKMN"] {
      #expect(try CrockfordLicenseCode(parsing: variant) == expected)
    }
  }

  @Test("Redacts plaintext in masked, description, and debugDescription")
  func redactionNeverExposesPlaintext() throws {
    let code = try CrockfordLicenseCode(parsing: "MRLY-ABCD-EFGH-JKMN-9XYZ")
    #expect(code.masked == "MRLY-••••-••••-••••-9XYZ")
    #expect(String(describing: code) == "MRLY-••••-••••-••••-9XYZ")
    #expect(String(reflecting: code) == "MRLY-••••-••••-••••-9XYZ")
    #expect(!code.description.contains("ABCD") && !code.debugDescription.contains("EFGH"))
  }

  @Test("Rejects invalid lengths and non-Crockford symbols")
  func rejectsInvalidInputs() {
    let badCases: [(String, CrockfordLicenseCodeError)] = [
      ("MRLY-ABCD-EFGH-JKMN", .invalidLength(12)), ("   ", .invalidLength(0)),
      ("MRLY-ABCD EFGH-JKMN-PQRS", .invalidLength(17)),
      ("MRLY-IIII-UUUU-LLLL-OOOO", .invalidCharacter("U")),
      ("MRLY-ABCD-EF H-JKMN-PQRS", .invalidCharacter(" ")),
    ]
    for (input, expectedError) in badCases {
      #expect(throws: expectedError) { try CrockfordLicenseCode(parsing: input) }
    }
  }
}

@Suite("Device Identity Store & Mac-Proof")
struct DeviceIdentityStoreTests {
  private func withTempStateURL(_ body: (URL) throws -> Void) throws {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("mac-relay-cloud-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try body(dir.appendingPathComponent("cloud-state.json"))
  }

  @Test("Persists Ed25519 key in Keychain and computes RFC 7638 JWK thumbprint")
  func keyPersistenceAndThumbprint() throws {
    try withTempStateURL { stateURL in
      let backend = MockCloudKeychainBackend()
      let store1 = DeviceIdentityStore(stateFileURL: stateURL, backend: backend)
      let jwk = try store1.jwk()
      let jkt = try store1.jwkThumbprint()
      let svc = RelayCorePaths.cloudKeychainService
      let acct = DeviceIdentityStore.privateKeyAccount
      #expect(backend.storedData(service: svc, account: acct)?.count == 32)
      #expect(jwk.canonicalJSON == #"{"crv":"Ed25519","kty":"OKP","x":"\#(jwk.x)"}"#)
      #expect(jkt == Base64URLCodec.encode(Data(SHA256.hash(data: Data(jwk.canonicalJSON.utf8)))))

      let store2 = DeviceIdentityStore(stateFileURL: stateURL, backend: backend)
      #expect(try store2.publicKey().rawRepresentation == store1.publicKey().rawRepresentation)
      #expect(try store2.jwkThumbprint() == jkt)
    }
  }

  @Test("Never deletes existing Keychain private key on transient read or update errors")
  func neverDeletesKeyOnErrors() throws {
    try withTempStateURL { stateURL in
      let backend = MockCloudKeychainBackend()
      let seeded = Curve25519.Signing.PrivateKey()
      let svc = RelayCorePaths.cloudKeychainService
      let acct = DeviceIdentityStore.privateKeyAccount
      backend.seed(service: svc, account: acct, data: seeded.rawRepresentation)
      backend.copyMatchingStatusOverride = KeychainStatus.interactionNotAllowed
      let store = DeviceIdentityStore(stateFileURL: stateURL, backend: backend)
      let deniedErr = DeviceIdentityError.keychainAccessDenied(KeychainStatus.interactionNotAllowed)
      #expect(throws: deniedErr) { try store.loadOrCreatePrivateKey() }
      #expect(backend.deleteCalls.isEmpty)
      #expect(backend.storedData(service: svc, account: acct) == seeded.rawRepresentation)

      backend.copyMatchingStatusOverride = nil
      backend.updateStatusOverride = KeychainStatus.authFailed
      let reloadedKey = try store.loadOrCreatePrivateKey()
      #expect(reloadedKey.rawRepresentation == seeded.rawRepresentation)
      #expect(backend.deleteCalls.isEmpty)
    }
  }

  @Test("Signs and verifies Mac-Proof JWS and rejects invalid parameters or tampering")
  func macProofSignAndVerify() throws {
    try withTempStateURL { stateURL in
      let fixedNow = Date(timeIntervalSince1970: 1_780_000_000)
      let store = DeviceIdentityStore(
        stateFileURL: stateURL, backend: MockCloudKeychainBackend(), now: { fixedNow }
      )
      let deviceID = "11111111-2222-4333-8444-555555555555"
      try store.updateSnapshot { $0.deviceId = deviceID }

      let aud = "https://api.mac-relay.com"
      let body = Data(#"{"hello":"world"}"#.utf8)
      let jti = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
      let token = try store.signMacProof(
        sub: "bind", aud: aud, method: "post", path: "/v1/activate", body: body, jti: jti
      )
      let pub = try store.publicKey()
      let claims = try DeviceIdentityStore.verifyMacProof(
        token, publicKey: pub, expectedAudience: aud, expectedMethod: "POST",
        expectedPath: "/v1/activate", expectedBody: body, now: fixedNow
      )
      #expect(claims.iss == deviceID && claims.sub == "bind" && claims.method == "POST")
      #expect(claims.path == "/v1/activate" && claims.jti == jti && claims.exp == claims.iat + 60)

      #expect(throws: DeviceIdentityError.self) {
        try DeviceIdentityStore.verifyMacProof(
          token, publicKey: pub, expectedBody: Data("tampered".utf8), now: fixedNow)
      }
      #expect(throws: DeviceIdentityError.self) {
        try store.signMacProof(sub: "bind", aud: aud, method: "GET", path: "/v1/a?q=1")
      }
      #expect(throws: DeviceIdentityError.self) {
        try store.signMacProof(sub: "bind", aud: aud, method: "GET", path: "/v1/a", ttlSeconds: 61)
      }
    }
  }

  @Test("Persists CloudStateSnapshot atomically with safe defaults and redaction")
  func cloudStateSnapshotPersistence() throws {
    try withTempStateURL { stateURL in
      let backend = MockCloudKeychainBackend()
      let store = DeviceIdentityStore(stateFileURL: stateURL, backend: backend)
      #expect(!store.snapshot().keepAwakeOnAC && !store.snapshot().cloudBridgeEnabled)

      let updated = try store.updateSnapshot { snap in
        snap.deviceId = "dev-1"
        snap.selectedSlot = 2
        snap.maskedCode = "MRLY-ABCD-EFGH-JKMN-9XYZ"
        snap.plan = .standardMonthly
        snap.entitlementState = .active
        snap.serverEpoch = 4
      }
      #expect(
        updated.maskedCode == "MRLY-••••-••••-••••-9XYZ" && !updated.keepAwakeOnAC
          && !updated.cloudBridgeEnabled)

      let reloaded = DeviceIdentityStore(stateFileURL: stateURL, backend: backend)
      #expect(reloaded.snapshot() == updated && !reloaded.lastLoadWasCorrupt)
      #expect(throws: DeviceIdentityError.invalidSlot(4)) {
        try reloaded.updateSnapshot { $0.selectedSlot = 4 }
      }

      try Data("{corrupt".utf8).write(to: stateURL)
      let corruptLoaded = DeviceIdentityStore(stateFileURL: stateURL, backend: backend)
      #expect(corruptLoaded.lastLoadWasCorrupt && corruptLoaded.snapshot() == .empty)
    }
  }
}

@Suite("Entitlement Verifier")
struct EntitlementVerifierTests {
  private let now = Date(timeIntervalSince1970: 1_780_000_000)

  private func makeClaims(
    thumbprint: String, iatOffset: Int64 = -60, nbfOffset: Int64 = -60, expOffset: Int64 = 86_400,
    state: CloudEntitlementState = .active, aud: String = RelayCorePaths.appBundleIdentifier
  ) -> EntitlementTokenClaims {
    let base = Int64(now.timeIntervalSince1970)
    return EntitlementTokenClaims(
      iss: "https://api.mac-relay.com", aud: aud, sub: "lic_123", deviceId: "dev_abc",
      cnf: EntitlementConfirmationClaim(jkt: thumbprint), epoch: 7, plan: .standardYearly,
      state: state, iat: base + iatOffset, nbf: base + nbfOffset, exp: base + expOffset,
      jti: "ent_001"
    )
  }

  @Test("Verifies valid EdDSA entitlement JWT, paused status, and grace expiry clipping")
  func validGraceAndPaused() throws {
    let issuerKey = Curve25519.Signing.PrivateKey()
    let jkt = Ed25519JWK(publicKey: Curve25519.Signing.PrivateKey().publicKey).jktThumbprint
    let verifier = EntitlementVerifier(
      pinnedKeysByKID: ["k1": issuerKey.publicKey], expectedIssuer: "https://api.mac-relay.com",
      clockSkewTolerance: 60
    )

    let activeJWT = try EntitlementVerifier.sign(
      claims: makeClaims(thumbprint: jkt), kid: "k1", privateKey: issuerKey)
    let active = try verifier.verify(activeJWT, expectedThumbprint: jkt, now: now)
    #expect(active.status == .active && active.isEntitled && active.licenseId == "lic_123")
    #expect(active.deviceId == "dev_abc" && active.epoch == 7 && active.plan == .standardYearly)

    let pausedJWT = try EntitlementVerifier.sign(
      claims: makeClaims(thumbprint: jkt, state: .paused), kid: "k1", privateKey: issuerKey
    )
    let paused = try verifier.verify(pausedJWT, expectedThumbprint: jkt, now: now)
    #expect(paused.status == .inactive && !paused.isEntitled)

    let graceDeadline = now.addingTimeInterval(3_600)
    let graceJWT = try EntitlementVerifier.sign(
      claims: makeClaims(thumbprint: jkt, state: .grace), kid: "k1", privateKey: issuerKey
    )
    let grace = try verifier.verify(
      graceJWT, expectedThumbprint: jkt, knownGraceEnd: graceDeadline, now: now)
    #expect(grace.status == .grace && grace.isEntitled && grace.effectiveExpiresAt == graceDeadline)
    #expect(throws: EntitlementVerificationError.expired) {
      try verifier.verify(
        graceJWT, expectedThumbprint: jkt, knownGraceEnd: graceDeadline,
        now: graceDeadline.addingTimeInterval(120))
    }
  }

  @Test("Rejects expired, >10d lifetime, wrong cnf.jkt, unknown kid, wrong aud/typ, and nbf")
  func rejectsInvalidEntitlements() throws {
    let issuerKey = Curve25519.Signing.PrivateKey()
    let jkt = Ed25519JWK(publicKey: Curve25519.Signing.PrivateKey().publicKey).jktThumbprint
    let verifier = EntitlementVerifier(
      pinnedKeysByKID: ["k1": issuerKey.publicKey], clockSkewTolerance: 300)
    #expect(verifier.clockSkewTolerance == 60)

    let tokenChecks: [(EntitlementTokenClaims, String, String, EntitlementVerificationError)] = [
      (
        makeClaims(thumbprint: jkt, iatOffset: -3_600, nbfOffset: -3_600, expOffset: -120), "k1",
        jkt, .expired
      ),
      (
        makeClaims(thumbprint: jkt, iatOffset: 0, nbfOffset: 0, expOffset: 864_001), "k1", jkt,
        .lifetimeExceeded(864_001)
      ),
      (
        makeClaims(thumbprint: jkt, iatOffset: 0, nbfOffset: 65, expOffset: 3_600), "k1", jkt,
        .notYetValid
      ),
      (makeClaims(thumbprint: jkt), "k1", "wrong-thumbprint", .thumbprintMismatch),
      (makeClaims(thumbprint: jkt), "k-unknown", jkt, .unknownKeyID("k-unknown")),
      (
        makeClaims(thumbprint: jkt, aud: "com.other.app"), "k1", jkt,
        .audienceMismatch("com.other.app")
      ),
    ]
    for (claims, kid, expectedJKT, expectedError) in tokenChecks {
      let jwt = try EntitlementVerifier.sign(claims: claims, kid: kid, privateKey: issuerKey)
      #expect(throws: expectedError) {
        try verifier.verify(jwt, expectedThumbprint: expectedJKT, now: now)
      }
    }

    let encoder = JSONEncoder()
    let hdr = Base64URLCodec.encode(
      try encoder.encode(EntitlementTokenHeader(alg: "EdDSA", typ: "mr-device+jwt", kid: "k1")))
    let pay = Base64URLCodec.encode(try encoder.encode(makeClaims(thumbprint: jkt)))
    let sig = Base64URLCodec.encode(try issuerKey.signature(for: Data("\(hdr).\(pay)".utf8)))
    #expect(throws: EntitlementVerificationError.unsupportedType("mr-device+jwt")) {
      try verifier.verify("\(hdr).\(pay).\(sig)", expectedThumbprint: jkt, now: now)
    }

    // Reject alg != "EdDSA" ("HS256", "RS256", "none") — both unsigned and signed forms
    for badAlg in ["HS256", "RS256", "none"] {
      let badHdr = Base64URLCodec.encode(
        try encoder.encode(
          EntitlementTokenHeader(alg: badAlg, typ: EntitlementVerifier.expectedType, kid: "k1")))
      let nonEmptySig = Base64URLCodec.encode(
        try issuerKey.signature(for: Data("\(badHdr).\(pay)".utf8)))
      #expect(throws: EntitlementVerificationError.unsupportedAlgorithm(badAlg)) {
        try verifier.verify("\(badHdr).\(pay).\(nonEmptySig)", expectedThumbprint: jkt, now: now)
      }
    }
    let noneHdr = Base64URLCodec.encode(
      try encoder.encode(
        EntitlementTokenHeader(alg: "none", typ: EntitlementVerifier.expectedType, kid: "k1")))
    #expect(throws: EntitlementVerificationError.malformedToken) {
      try verifier.verify("\(noneHdr).\(pay).", expectedThumbprint: jkt, now: now)
    }

    // Reject wrong issuer signing key under known kid
    let wrongIssuerKey = Curve25519.Signing.PrivateKey()
    let wrongKeyJWT = try EntitlementVerifier.sign(
      claims: makeClaims(thumbprint: jkt), kid: "k1", privateKey: wrongIssuerKey)
    #expect(throws: EntitlementVerificationError.invalidSignature) {
      try verifier.verify(wrongKeyJWT, expectedThumbprint: jkt, now: now)
    }
  }
}

@Suite("Keep Awake Controller")
struct KeepAwakeControllerTests {
  @MainActor
  @Test("Enforces default OFF, full precondition matrix, sleep/wake, errors, and teardown")
  func stateMatrix() {
    let provider = MockPowerAssertionProvider()
    provider.onACPower = true
    let controller = KeepAwakeController(powerProvider: provider)
    #expect(!controller.state.optedIn && !controller.isAssertionActive)

    controller.updateConditions(isEntitled: true, isTunnelConnected: true, permissionsHealthy: true)
    #expect(!controller.isAssertionActive && provider.acquireCount == 0)

    controller.setOptedIn(true)
    #expect(controller.isAssertionActive && provider.acquireCount == 1)

    provider.onACPower = false
    controller.refreshPowerSource()
    #expect(!controller.isAssertionActive && provider.activeIDs.isEmpty)
    provider.onACPower = true
    controller.refreshPowerSource()
    #expect(controller.isAssertionActive)

    controller.setEntitled(false)
    #expect(!controller.isAssertionActive)
    controller.setEntitled(true)
    #expect(controller.isAssertionActive)
    controller.setPermissionsHealthy(false)
    #expect(!controller.isAssertionActive)
    controller.setPermissionsHealthy(true)
    #expect(controller.isAssertionActive)
    controller.setTunnelConnected(false)
    #expect(!controller.isAssertionActive)
    controller.setTunnelConnected(true)
    #expect(controller.isAssertionActive)

    controller.handleWillSleep()
    #expect(!controller.isAssertionActive)
    controller.handleDidWake()
    #expect(controller.isAssertionActive)

    controller.setOptedIn(false)
    provider.shouldThrowOnAcquire = true
    controller.setOptedIn(true)
    #expect(!controller.isAssertionActive && controller.state.lastErrorDescription != nil)
    provider.shouldThrowOnAcquire = false
    controller.setOptedIn(false)
    controller.setOptedIn(true)
    #expect(controller.isAssertionActive)
    controller.teardown()
    #expect(!controller.isAssertionActive && provider.activeIDs.isEmpty)
  }
}

@Suite("Cloud Deep Link & Mock Bridge Client")
struct CloudBridgeTests {
  @Test("Deep-link parser enforces strict URL shape and rejects durable MRLY codes")
  func deepLinkValidation() throws {
    let validURL = try #require(URL(string: "mac-relay://activate?code=act_single_use_123"))
    #expect(CloudDeepLinkParser.parse(validURL) == .success("act_single_use_123"))

    let rejectedCases: [(String, CloudDeepLinkError)] = [
      ("https://activate?code=abc", .invalidScheme), ("mac-relay://manage?code=abc", .invalidHost),
      ("mac-relay://activate/extra?code=abc", .unexpectedPath),
      ("mac-relay://activate?code=abc#frag", .fragmentNotAllowed),
      ("mac-relay://activate?code=abc&extra=1", .invalidQueryParameters),
      ("mac-relay://activate?code=", .emptyCode),
      ("mac-relay://activate?code=abc%20def", .illegalCharacters),
      ("mac-relay://activate?code=MRLY-ABCD-EFGH-JKMN-PQRS", .durableCodeNotAllowed),
      ("mac-relay://activate?code=mrly0000000000000000", .durableCodeNotAllowed),
      ("mac-relay://activate?code=\(String(repeating: "a", count: 257))", .codeTooLong(257)),
    ]
    for (rawURL, expectedError) in rejectedCases {
      #expect(
        CloudDeepLinkParser.parse(try #require(URL(string: rawURL))) == .failure(expectedError))
    }
  }

  @Test("MockCloudBridgeClient handles slots, pairing, grants, and monotonic subset policy sync")
  func mockBridgeFlows() async throws {
    let code = try CrockfordLicenseCode(parsing: "MRLY-ABCD-EFGH-JKMN-9XYZ")
    let client = MockCloudBridgeClient(validCodes: [code], validTickets: ["act_1"])
    let (k1, k2, k3, k4) = (
      Curve25519.Signing.PrivateKey(), Curve25519.Signing.PrivateKey(),
      Curve25519.Signing.PrivateKey(), Curve25519.Signing.PrivateKey()
    )
    let activation = try await client.activate(
      licenseCode: code, slot: nil, deviceId: "dev-1", publicKey: k1.publicKey)
    #expect(activation.slot == 1 && activation.maskedCode == code.masked)

    let verifier = EntitlementVerifier(pinnedKeysByKID: ["mock-k1": client.issuerPublicKey])
    let verified = try verifier.verify(
      try #require(activation.status.entitlementJWT),
      expectedThumbprint: Ed25519JWK(publicKey: k1.publicKey).jktThumbprint,
      expectedDeviceId: "dev-1"
    )
    #expect(verified.isEntitled)

    _ = try await client.activate(
      ticket: "act_1", slot: nil, deviceId: "dev-2", publicKey: k2.publicKey)
    await #expect(throws: CloudBridgeError.invalidTicket) {
      _ = try await client.activate(
        ticket: "act_1", slot: nil, deviceId: "dev-3", publicKey: k3.publicKey)
    }

    _ = try await client.activate(
      licenseCode: code, slot: nil, deviceId: "dev-3", publicKey: k3.publicKey)
    await #expect(throws: CloudBridgeError.seatLimitReached) {
      _ = try await client.activate(
        licenseCode: code, slot: nil, deviceId: "dev-4", publicKey: k4.publicKey)
    }
    try await client.unbindSlot(deviceId: "dev-1", targetDeviceId: "dev-3")
    #expect(
      try await client.activate(
        licenseCode: code, slot: nil, deviceId: "dev-4", publicKey: k4.publicKey
      ).slot == 3)

    let validPolicy = MCPPolicySnapshot(policyVersion: 2, local: [.messages], remote: [.messages])
    #expect(try await client.syncRemotePolicy(deviceId: "dev-1", policy: validPolicy) == 2)
    let pairing = try await client.issuePairingCode(deviceId: "dev-1")
    #expect(pairing.pairCode.count == 6)
    try await client.confirmPairing(deviceId: "dev-1", requestId: pairing.requestId, approved: true)
    let grants = try await client.listGrants(deviceId: "dev-1")
    #expect(grants.count == 1)
    try await client.revokeGrant(deviceId: "dev-1", grantId: grants[0].grantId)
    #expect(try await client.listGrants(deviceId: "dev-1").isEmpty)

    let denied = try await client.issuePairingCode(deviceId: "dev-1")
    try await client.confirmPairing(deviceId: "dev-1", requestId: denied.requestId, approved: false)
    #expect(try await client.listGrants(deviceId: "dev-1").isEmpty)

    await client.seedTicket("act_challenge")
    let chg = try await client.requestActivationChallenge(
      ticket: "act_challenge", deviceId: "dev-5", publicKey: k3.publicKey)
    await #expect(throws: CloudBridgeError.matchCodeMismatch) {
      _ = try await client.confirmActivationChallenge(
        challengeId: chg.challengeId, matchCode: "000000", slot: nil)
    }

    // Replaying identical state after a lost acknowledgment must not change the session.
    #expect(try await client.syncRemotePolicy(deviceId: "dev-1", policy: validPolicy) == 2)
    let conflict = MCPPolicySnapshot(policyVersion: 2, local: [.messages], remote: [])
    await #expect(throws: CloudBridgeError.stalePolicyVersion(expectedGreaterThan: 2, got: 2)) {
      _ = try await client.syncRemotePolicy(deviceId: "dev-1", policy: conflict)
    }
    var invalidSubset = MCPPolicySnapshot(policyVersion: 3, local: [.messages], remote: [.messages])
    invalidSubset.remote.insert(.photos)
    await #expect(
      throws: CloudBridgeError.invalidPolicy("remote sources must be a subset of local sources.")
    ) {
      _ = try await client.syncRemotePolicy(deviceId: "dev-1", policy: invalidSubset)
    }
  }
}
