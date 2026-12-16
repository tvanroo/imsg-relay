import CryptoKit
import Foundation
import RelayCore
import RelayReadModel

private struct MockBoundDevice {
  var deviceId: String
  var slot: Int
  var publicKey: Curve25519.Signing.PublicKey
  var lastSeen: Date
  var remoteSources: Set<MCPSource>
  var policy: CloudDevicePolicy?
  var remoteContentSources: Set<MCPSource> { policy?.remoteContentSources ?? [] }
  var catalogRevision: Int { policy?.catalogRevision ?? MCPCatalogRevision.legacy.rawValue }
}

private struct MockPendingChallenge {
  let challengeId: String
  let ticket: String
  let matchCode: String
  let deviceId: String
  let publicKey: Curve25519.Signing.PublicKey
  let expiresAt: Date
}

private struct MockPendingPairing {
  let request: CloudPairingRequest
  let deviceId: String
}

/// Deterministic in-memory test double for `CloudBridgeClientProtocol`
/// with signed `mr-entitlement+jwt` local display/preview support.
public actor MockCloudBridgeClient: CloudBridgeClientProtocol {
  public static let maxSlots = 3

  private let licenseId: String
  private let validCodes: Set<String>
  private var availableTickets: Set<String>
  private var plan: CloudPlan
  private var state: CloudEntitlementState
  private var periodEnd: Date
  private var graceEnd: Date?
  private var serverEpoch: Int
  private let initialPolicyVersion: Int
  private let issuerOrigin: String
  private let issuerKID: String
  private let issuerPrivateKey: Curve25519.Signing.PrivateKey
  private let now: @Sendable () -> Date

  private var boundDevicesBySlot: [Int: MockBoundDevice] = [:]
  private var challenges: [String: MockPendingChallenge] = [:]
  private var pairings: [String: MockPendingPairing] = [:]
  private var grants: [CloudAuthorizedGrant] = []
  private var codeCounter: Int = 100_000
  private var idCounter: Int = 1

  public init(
    licenseId: String = "lic_mock_001",
    validCodes: [CrockfordLicenseCode] = [],
    validTickets: [String] = [],
    plan: CloudPlan = .standardMonthly,
    state: CloudEntitlementState = .active,
    periodEnd: Date = Date().addingTimeInterval(30 * 86_400),
    graceEnd: Date? = nil,
    serverEpoch: Int = 1,
    initialPolicyVersion: Int = 0,
    issuerOrigin: String = "https://api.mac-relay.com",
    issuerKID: String = "mock-k1",
    issuerPrivateKey: Curve25519.Signing.PrivateKey = Curve25519.Signing.PrivateKey(),
    now: @escaping @Sendable () -> Date = Date.init
  ) {
    self.licenseId = licenseId
    self.validCodes = Set(validCodes.map(\.canonical))
    self.availableTickets = Set(validTickets)
    self.plan = plan
    self.state = state
    self.periodEnd = periodEnd
    self.graceEnd = graceEnd
    self.serverEpoch = serverEpoch
    self.initialPolicyVersion = initialPolicyVersion
    self.issuerOrigin = issuerOrigin
    self.issuerKID = issuerKID
    self.issuerPrivateKey = issuerPrivateKey
    self.now = now
  }

  public nonisolated var issuerPublicKey: Curve25519.Signing.PublicKey {
    issuerPrivateKey.publicKey
  }

  public func setEntitlementState(
    _ newState: CloudEntitlementState,
    graceEnd: Date? = nil,
    periodEnd: Date? = nil
  ) {
    self.state = newState
    self.graceEnd = graceEnd
    if let periodEnd {
      self.periodEnd = periodEnd
    }
    self.serverEpoch += 1
  }

  public func seedTicket(_ ticket: String) {
    availableTickets.insert(ticket)
  }

  public func seedOccupiedSlot(
    slot: Int,
    deviceId: String,
    publicKey: Curve25519.Signing.PublicKey,
    remoteSources: Set<MCPSource> = []
  ) throws {
    guard (1...Self.maxSlots).contains(slot) else {
      throw CloudBridgeError.invalidSlot(slot)
    }
    boundDevicesBySlot[slot] = MockBoundDevice(
      deviceId: deviceId,
      slot: slot,
      publicKey: publicKey,
      lastSeen: now(),
      remoteSources: remoteSources
    )
  }

  public func activate(
    licenseCode: CrockfordLicenseCode,
    slot: Int?,
    deviceId: String,
    publicKey: Curve25519.Signing.PublicKey
  ) async throws -> CloudActivationResult {
    guard validCodes.contains(licenseCode.canonical) else {
      throw CloudBridgeError.invalidCredentials
    }
    return try bindDevice(
      deviceId: deviceId,
      publicKey: publicKey,
      requestedSlot: slot,
      maskedCode: licenseCode.masked
    )
  }

  public func activate(
    ticket: String,
    slot: Int?,
    deviceId: String,
    publicKey: Curve25519.Signing.PublicKey
  ) async throws -> CloudActivationResult {
    guard availableTickets.remove(ticket) != nil else {
      throw CloudBridgeError.invalidTicket
    }
    return try bindDevice(
      deviceId: deviceId,
      publicKey: publicKey,
      requestedSlot: slot,
      maskedCode: "MRLY-••••-••••-••••-TICK"
    )
  }

  public func startTrial(
    deviceId: String,
    publicKey: Curve25519.Signing.PublicKey
  ) async throws -> CloudActivationResult {
    let trialEnd = now().addingTimeInterval(90 * 60)
    self.periodEnd = trialEnd
    self.state = .active
    let res = try bindDevice(
      deviceId: deviceId,
      publicKey: publicKey,
      requestedSlot: 1,
      maskedCode: "TRIAL-90MIN"
    )
    return CloudActivationResult(
      licenseId: res.licenseId,
      deviceId: res.deviceId,
      slot: res.slot,
      maskedCode: res.maskedCode,
      status: res.status,
      trialExpiresAt: trialEnd
    )
  }

  public func requestActivationChallenge(
    ticket: String,
    deviceId: String,
    publicKey: Curve25519.Signing.PublicKey
  ) async throws -> CloudActivationChallenge {
    guard availableTickets.contains(ticket) else {
      throw CloudBridgeError.invalidTicket
    }
    let challengeId = nextOpaqueID(prefix: "chg")
    let matchCode = nextSixDigitCode()
    let expiresAt = now().addingTimeInterval(120)
    challenges[challengeId] = MockPendingChallenge(
      challengeId: challengeId,
      ticket: ticket,
      matchCode: matchCode,
      deviceId: deviceId,
      publicKey: publicKey,
      expiresAt: expiresAt
    )
    return CloudActivationChallenge(
      challengeId: challengeId,
      matchCode: matchCode,
      expiresAt: expiresAt
    )
  }

  public func confirmActivationChallenge(
    challengeId: String,
    matchCode: String,
    slot: Int?
  ) async throws -> CloudActivationResult {
    guard let challenge = challenges.removeValue(forKey: challengeId) else {
      throw CloudBridgeError.challengeNotFound
    }
    guard now() < challenge.expiresAt else {
      throw CloudBridgeError.challengeExpired
    }
    guard challenge.matchCode == matchCode else {
      throw CloudBridgeError.matchCodeMismatch
    }
    guard availableTickets.remove(challenge.ticket) != nil else {
      throw CloudBridgeError.invalidTicket
    }
    return try bindDevice(
      deviceId: challenge.deviceId,
      publicKey: challenge.publicKey,
      requestedSlot: slot,
      maskedCode: "MRLY-••••-••••-••••-TICK"
    )
  }

  public func fetchStatus(deviceId: String) async throws -> CloudRemoteStatus {
    let device = try requireBoundDevice(deviceId: deviceId)
    return try buildStatus(for: device)
  }

  public func listSlots(deviceId: String) async throws -> [CloudSlotSummary] {
    _ = try requireBoundDevice(deviceId: deviceId)
    return slotSummaries(currentDeviceId: deviceId)
  }

  public func unbindSlot(deviceId: String, targetDeviceId: String) async throws {
    _ = try requireBoundDevice(deviceId: deviceId)
    guard let slot = boundDevicesBySlot.first(where: { $0.value.deviceId == targetDeviceId })?.key
    else {
      throw CloudBridgeError.deviceNotBound
    }
    boundDevicesBySlot.removeValue(forKey: slot)
    grants.removeAll { $0.deviceId == targetDeviceId }
    pairings = pairings.filter { $0.value.deviceId != targetDeviceId }
    serverEpoch += 1
  }

  public func issuePairingCode(deviceId: String) async throws -> CloudPairingRequest {
    let device = try requireBoundDevice(deviceId: deviceId)
    guard state.allowsBridgeExecution else {
      throw CloudBridgeError.licenseNotActive(state)
    }
    let requestId = nextOpaqueID(prefix: "pair")
    let request = CloudPairingRequest(
      requestId: requestId,
      pairCode: nextSixDigitCode(),
      clientId: nextOpaqueID(prefix: "cli"),
      origin: "https://claude.ai",
      requestedSources: device.remoteSources,
      requestsPhotoPreview: false,
      expiresAt: now().addingTimeInterval(120)
    )
    pairings[requestId] = MockPendingPairing(request: request, deviceId: deviceId)
    return request
  }

  public func confirmPairing(deviceId: String, requestId: String, approved: Bool) async throws {
    let device = try requireBoundDevice(deviceId: deviceId)
    guard let pending = pairings[requestId],
      pending.deviceId == deviceId
    else {
      throw CloudBridgeError.pairingNotFound
    }
    pairings.removeValue(forKey: requestId)
    guard now() < pending.request.expiresAt else {
      throw CloudBridgeError.pairingExpired
    }
    guard approved else { return }

    let requested = pending.request.requestedSources.intersection(device.remoteSources)
    guard !requested.isEmpty else { return }
    let grant = CloudAuthorizedGrant(
      grantId: nextOpaqueID(prefix: "grt"),
      clientId: pending.request.clientId,
      clientName: "Mock AI Client",
      deviceId: deviceId,
      sources: requested.filter { !$0.isExpanded },
      allowsPhotoPreview: pending.request.requestsPhotoPreview,
      expiresAt: now().addingTimeInterval(30 * 86_400),
      requestedSources: requested,
      requestedContentSources: device.remoteContentSources.intersection(requested),
      pendingApproval: requested.contains(where: \.isExpanded)
    )
    grants.append(grant)
  }

  public func listGrants(deviceId: String) async throws -> [CloudAuthorizedGrant] {
    _ = try requireBoundDevice(deviceId: deviceId)
    let date = now()
    return grants.filter { $0.isActive(on: deviceId, at: date) }
  }

  public func updateGrant(
    deviceId: String, grantId: String, grantRevision: Int, catalogRevision: Int,
    sources: Set<MCPSource>, contentSources: Set<MCPSource>
  ) async throws -> CloudAuthorizedGrant {
    try await updateGrant(
      deviceId: deviceId, grantId: grantId, grantRevision: grantRevision,
      catalogRevision: catalogRevision, sources: sources, contentSources: contentSources,
      approveAdditionalSources: false)
  }

  public func updateGrant(
    deviceId: String, grantId: String, grantRevision: Int, catalogRevision: Int,
    sources: Set<MCPSource>, contentSources: Set<MCPSource>, approveAdditionalSources: Bool
  ) async throws -> CloudAuthorizedGrant {
    let device = try requireBoundDevice(deviceId: deviceId)
    guard state.allowsBridgeExecution else { throw CloudBridgeError.licenseNotActive(state) }
    guard
      let index = grants.firstIndex(where: {
        $0.grantId == grantId && $0.isActive(on: deviceId, at: now())
      })
    else { throw CloudBridgeError.grantNotFound }
    let previous = grants[index]
    guard previous.grantRevision == grantRevision else { throw CloudBridgeError.staleGrantRevision }
    try CloudGrantConsent.validate(
      grantRevision: grantRevision, catalogRevision: catalogRevision, sources: sources,
      contentSources: contentSources)
    let additional =
      !sources.isSubset(of: previous.requestedSources)
      || !contentSources.isSubset(of: previous.requestedContentSources)
    guard catalogRevision <= device.catalogRevision, additional == approveAdditionalSources,
      !additional
        || (approveAdditionalSources && !previous.pendingApproval
          && sources.subtracting(previous.requestedSources).allSatisfy(\.isExpanded)),
      sources.isSubset(of: device.remoteSources),
      contentSources.isSubset(of: device.remoteContentSources)
    else {
      throw CloudBridgeError.invalidPolicy("Access exceeds the assistant request or Mac settings.")
    }
    let updated = CloudAuthorizedGrant(
      grantId: grantId, clientId: previous.clientId, clientName: previous.clientName,
      pairCodeMask: previous.pairCodeMask, deviceId: deviceId, sources: sources,
      allowsPhotoPreview: previous.allowsPhotoPreview, createdAt: previous.createdAt,
      expiresAt: previous.expiresAt, grantRevision: grantRevision + 1,
      catalogRevision: catalogRevision,
      contentSources: contentSources, requestedSources: previous.requestedSources.union(sources),
      requestedContentSources: previous.requestedContentSources.union(contentSources))
    grants[index] = updated
    return updated
  }

  public func revokeGrant(deviceId: String, grantId: String) async throws {
    _ = try requireBoundDevice(deviceId: deviceId)
    guard let idx = grants.firstIndex(where: { $0.grantId == grantId && $0.deviceId == deviceId })
    else { throw CloudBridgeError.grantNotFound }
    grants.remove(at: idx)
  }

  public func syncRemotePolicy(deviceId: String, policy: MCPPolicySnapshot) async throws -> Int {
    var device = try requireBoundDevice(deviceId: deviceId)
    let next = try CloudDevicePolicy(policy)
    if next == device.policy { return next.version }
    let version = device.policy?.version ?? initialPolicyVersion
    guard next.version > version else {
      throw CloudBridgeError.stalePolicyVersion(expectedGreaterThan: version, got: next.version)
    }
    if next.changesAccess(from: device.policy) {
      pairings = pairings.filter { $0.value.deviceId != deviceId }
    }
    grants = grants.map { $0.deviceId == deviceId ? $0.narrowed(to: next) : $0 }
    device.policy = next
    device.remoteSources = policy.remote
    device.lastSeen = now()
    boundDevicesBySlot[device.slot] = device
    return next.version
  }
}

extension MockCloudBridgeClient {
  private func bindDevice(
    deviceId: String,
    publicKey: Curve25519.Signing.PublicKey,
    requestedSlot: Int?,
    maskedCode: String
  ) throws -> CloudActivationResult {
    let targetSlot: Int
    if let existingSlot = boundDevicesBySlot.first(where: { $0.value.deviceId == deviceId })?.key {
      if let requestedSlot, requestedSlot != existingSlot {
        guard (1...Self.maxSlots).contains(requestedSlot) else {
          throw CloudBridgeError.invalidSlot(requestedSlot)
        }
        guard boundDevicesBySlot[requestedSlot] == nil else {
          throw CloudBridgeError.slotOccupied(requestedSlot)
        }
        boundDevicesBySlot.removeValue(forKey: existingSlot)
        targetSlot = requestedSlot
      } else {
        targetSlot = existingSlot
      }
    } else if let requestedSlot {
      guard (1...Self.maxSlots).contains(requestedSlot) else {
        throw CloudBridgeError.invalidSlot(requestedSlot)
      }
      if let occupant = boundDevicesBySlot[requestedSlot], occupant.deviceId != deviceId {
        throw CloudBridgeError.slotOccupied(requestedSlot)
      }
      targetSlot = requestedSlot
    } else if let freeSlot = (1...Self.maxSlots).first(where: { boundDevicesBySlot[$0] == nil }) {
      targetSlot = freeSlot
    } else {
      throw CloudBridgeError.seatLimitReached
    }

    let bound = MockBoundDevice(
      deviceId: deviceId,
      slot: targetSlot,
      publicKey: publicKey,
      lastSeen: now(),
      remoteSources: boundDevicesBySlot[targetSlot]?.remoteSources ?? [],
      policy: boundDevicesBySlot[targetSlot]?.policy
    )
    boundDevicesBySlot[targetSlot] = bound
    serverEpoch += 1
    let status = try buildStatus(for: bound)
    return CloudActivationResult(
      licenseId: licenseId,
      deviceId: deviceId,
      slot: targetSlot,
      maskedCode: maskedCode,
      status: status
    )
  }

  private func requireBoundDevice(deviceId: String) throws -> MockBoundDevice {
    guard let match = boundDevicesBySlot.values.first(where: { $0.deviceId == deviceId }) else {
      throw CloudBridgeError.deviceNotBound
    }
    return match
  }

  private func slotSummaries(currentDeviceId: String) -> [CloudSlotSummary] {
    boundDevicesBySlot.keys.sorted().compactMap { slot in
      guard let device = boundDevicesBySlot[slot] else { return nil }
      return CloudSlotSummary(
        deviceId: device.deviceId,
        slot: device.slot,
        lastSeen: device.lastSeen,
        remoteSources: device.remoteSources,
        isCurrentDevice: device.deviceId == currentDeviceId,
        remoteContentSources: device.remoteContentSources,
        catalogRevision: device.catalogRevision
      )
    }
  }

  private func buildStatus(for device: MockBoundDevice) throws -> CloudRemoteStatus {
    let current = now()
    let iat = Int64(current.timeIntervalSince1970.rounded(.down))
    let exp = iat + EntitlementVerifier.maxOfflineLifetimeSeconds
    let graceEpoch = graceEnd.map { Int64($0.timeIntervalSince1970.rounded(.down)) }
    let thumbprint = Ed25519JWK(publicKey: device.publicKey).jktThumbprint

    let claims = EntitlementTokenClaims(
      iss: issuerOrigin,
      aud: RelayCorePaths.appBundleIdentifier,
      sub: licenseId,
      deviceId: device.deviceId,
      cnf: EntitlementConfirmationClaim(jkt: thumbprint),
      epoch: serverEpoch,
      plan: plan,
      state: state,
      iat: iat,
      nbf: iat,
      exp: exp,
      jti: nextOpaqueID(prefix: "ent"),
      graceEnd: graceEpoch
    )
    let jwt = try EntitlementVerifier.sign(
      claims: claims,
      kid: issuerKID,
      privateKey: issuerPrivateKey
    )
    return CloudRemoteStatus(
      licenseId: licenseId,
      plan: plan,
      state: state,
      periodEnd: periodEnd,
      graceEnd: graceEnd,
      serverEpoch: serverEpoch,
      entitlementJWT: jwt,
      devices: slotSummaries(currentDeviceId: device.deviceId),
      grants: grants.filter { $0.deviceId == device.deviceId }
    )
  }

  private func nextSixDigitCode() -> String {
    codeCounter += 1
    return String(format: "%06d", codeCounter % 1_000_000)
  }

  private func nextOpaqueID(prefix: String) -> String {
    idCounter += 1
    return "\(prefix)_mock_\(idCounter)"
  }
}
