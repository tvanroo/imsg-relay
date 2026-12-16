import CryptoKit
import Foundation
import RelayCore
import RelayReadModel

public struct CloudHTTPResponse: Equatable, Sendable {
  public let statusCode: Int
  public let headers: [String: String]
  public let body: Data
  public init(statusCode: Int, headers: [String: String] = [:], body: Data = Data()) {
    self.statusCode = statusCode
    self.headers = headers
    self.body = body
  }
  public func headerValue(for name: String) -> String? {
    headers.first { $0.key.lowercased() == name.lowercased() }?.value
  }
}

public protocol CloudHTTPTransport: Sendable {
  func send(_ request: URLRequest) async throws -> CloudHTTPResponse
}

public final class URLSessionCloudHTTPTransport: CloudHTTPTransport, @unchecked Sendable {
  private let session: URLSession
  public init(requestTimeout: TimeInterval = 15, resourceTimeout: TimeInterval = 30) {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
    cfg.urlCache = nil
    cfg.httpCookieStorage = nil
    cfg.httpShouldSetCookies = false
    cfg.timeoutIntervalForRequest = requestTimeout
    cfg.timeoutIntervalForResource = resourceTimeout
    self.session = URLSession(configuration: cfg)
  }
  public func send(_ request: URLRequest) async throws -> CloudHTTPResponse {
    let (data, res) = try await session.data(for: request)
    guard let http = res as? HTTPURLResponse else {
      throw LiveCloudClientError.invalidResponse("No HTTPURLResponse.")
    }
    var hdrs: [String: String] = [:]
    for (k, v) in http.allHeaderFields { if let ks = k as? String { hdrs[ks] = "\(v)" } }
    return CloudHTTPResponse(statusCode: http.statusCode, headers: hdrs, body: data)
  }
}

public struct CloudManagementSession: Equatable, Sendable {
  public let cookieValue, csrfToken, siteOrigin: String
  public init(cookieValue: String, csrfToken: String, siteOrigin: String) {
    self.cookieValue = cookieValue
    self.csrfToken = csrfToken
    self.siteOrigin = siteOrigin
  }
}

public struct CloudTunnelCredentials: Sendable {
  public let wssURL: URL, expiresAt: Date, replyGroup: String, sessionEpoch: Int
  public let connectionNonce: String?, gatewayPublicKey: Curve25519.Signing.PublicKey?
  public init(
    wssURL: URL, expiresAt: Date, replyGroup: String, sessionEpoch: Int,
    connectionNonce: String? = nil, gatewayPublicKey: Curve25519.Signing.PublicKey? = nil
  ) {
    self.wssURL = wssURL
    self.expiresAt = expiresAt
    self.replyGroup = replyGroup
    self.sessionEpoch = sessionEpoch
    self.connectionNonce = connectionNonce
    self.gatewayPublicKey = gatewayPublicKey
  }
}

public protocol CloudTunnelNegotiating: Sendable {
  func negotiateTunnel(
    deviceId: String, ephemeralPublicKey: Curve25519.KeyAgreement.PublicKey, policyVersion: Int
  ) async throws -> CloudTunnelCredentials
}

public enum LiveCloudClientError: Error, LocalizedError, Equatable, Sendable {
  case invalidBaseURL, missingLicenseContext
  case invalidDeviceID(String)
  case invalidResponse(String)
  case insecureTunnelURL(String)
  case rateLimited(retryAfterSeconds: Int?)
  case httpError(statusCode: Int, code: String?, retryAfterSeconds: Int?)

  public var errorDescription: String? {
    switch self {
    case .invalidBaseURL:
      return "Cloud Bridge endpoint URL is invalid."
    case .missingLicenseContext:
      return "This Mac is not activated with a Mac Relay Cloud license yet."
    case .invalidDeviceID:
      return "Local device identity is invalid. Reset and re-activate this Mac."
    case .invalidResponse(let detail):
      return "Unexpected response from Mac Relay Cloud (\(detail))."
    case .insecureTunnelURL:
      return "Cloud Bridge rejected an insecure tunnel URL."
    case .rateLimited(let retry):
      if let retry {
        return "Too many requests to Mac Relay Cloud. Try again in \(retry)s."
      }
      return "Too many requests to Mac Relay Cloud. Please wait a moment and try again."
    case .httpError(let statusCode, let code, _):
      if let code, !code.isEmpty {
        return "Mac Relay Cloud returned HTTP \(statusCode) (\(code))."
      }
      return "Mac Relay Cloud returned HTTP \(statusCode)."
    }
  }
}

public actor LiveCloudBridgeClient: CloudBridgeClientProtocol, CloudTunnelNegotiating {
  private typealias Challenge = (
    ticket: String, deviceId: String, pub: Curve25519.Signing.PublicKey
  )

  private let baseURL: URL
  private let proofAudience: String
  private let identityStore: DeviceIdentityStore
  private let entitlementVerifier: EntitlementVerifier
  private let transport: any CloudHTTPTransport
  private let gatewayPublicKey: Curve25519.Signing.PublicKey?
  private let managementSession: CloudManagementSession?
  private let allowInsecureLocalTunnelURL: Bool
  private let now: @Sendable () -> Date
  private var cachedLicenseId: String?
  private var lastKnownPolicyVersion = 0
  private var pendingChallenges: [String: Challenge] = [:]

  public init(
    baseURL: URL = URL(string: "https://api.mac-relay.com")!, proofAudience: String? = nil,
    identityStore: DeviceIdentityStore = DeviceIdentityStore(),
    entitlementVerifier: EntitlementVerifier,
    transport: any CloudHTTPTransport = URLSessionCloudHTTPTransport(),
    gatewayPublicKey: Curve25519.Signing.PublicKey? = nil,
    managementSession: CloudManagementSession? = nil,
    initialLicenseId: String? = nil, allowInsecureLocalTunnelURL: Bool = false,
    now: @escaping @Sendable () -> Date = Date.init
  ) {
    self.baseURL = baseURL
    let p = baseURL.port.map { ":\($0)" } ?? ""
    let origin = baseURL.scheme.flatMap { s in baseURL.host.map { "\(s)://\($0)\(p)" } }
    self.proofAudience = proofAudience ?? origin ?? baseURL.absoluteString
    self.identityStore = identityStore
    self.entitlementVerifier = entitlementVerifier
    self.transport = transport
    self.gatewayPublicKey = gatewayPublicKey
    self.managementSession = managementSession
    self.cachedLicenseId = initialLicenseId
    self.allowInsecureLocalTunnelURL = allowInsecureLocalTunnelURL
    self.now = now
  }

  public func activate(
    licenseCode: CrockfordLicenseCode, slot: Int?, deviceId: String,
    publicKey: Curve25519.Signing.PublicKey
  ) async throws -> CloudActivationResult {
    try await bind(
      "licenseCode", licenseCode.canonical, licenseCode.masked, slot, deviceId, publicKey, .bind)
  }

  public func activate(
    ticket: String, slot: Int?, deviceId: String, publicKey: Curve25519.Signing.PublicKey
  ) async throws -> CloudActivationResult {
    try await bind(
      "activationTicket", ticket, "MRLY-••••-••••-••••-TICK", slot, deviceId, publicKey, .bindTkt)
  }

  public func startTrial(
    deviceId: String, publicKey: Curve25519.Signing.PublicKey
  ) async throws -> CloudActivationResult {
    try validateDevice(id: deviceId, key: publicKey, slot: nil)
    let res = try await req(
      "POST", "/v1/devices/trial",
      ["deviceId": deviceId, "publicKey": Base64URLCodec.encode(publicKey.rawRepresentation)],
      .device("trial", deviceId), .bind)
    guard let licId = res["licenseId"]?.stringValue, let resDev = res["deviceId"]?.stringValue,
      let assigned = res["slot"]?.intValue, let jwt = res["entitlement"]?["jwt"]?.stringValue
    else { throw badRes("Missing /v1/devices/trial fields.") }
    let trialExp = res["trialExpiresAt"]?.epochDate ?? now().addingTimeInterval(90 * 60)
    let v = try verifyAndPersist(jwt, deviceId: resDev, slot: Int(assigned), masked: "TRIAL-90MIN")
    try identityStore.updateSnapshot { snapshot in
      snapshot.trialExpiresAtEpoch = Int64(trialExp.timeIntervalSince1970)
      snapshot.periodEndEpoch = Int64(trialExp.timeIntervalSince1970)
    }
    return CloudActivationResult(
      licenseId: licId, deviceId: resDev, slot: Int(assigned), maskedCode: "TRIAL-90MIN",
      status: makeStatus(v, devId: resDev, slot: Int(assigned), jwt: jwt, snap: nil),
      trialExpiresAt: trialExp)
  }

  public func requestActivationChallenge(
    ticket: String, deviceId: String, publicKey: Curve25519.Signing.PublicKey
  ) async throws -> CloudActivationChallenge {
    try validateDevice(id: deviceId, key: publicKey)
    let body: [String: Any] = [
      "activationTicket": ticket, "deviceId": deviceId,
      "publicKey": Base64URLCodec.encode(publicKey.rawRepresentation),
    ]
    let res = try await req(
      "POST", "/v1/activation/request", body, .device("bind", deviceId), .actReq)
    guard let id = res["requestId"]?.stringValue, let match = res["match"]?.stringValue,
      let exp = res["expires"]?.epochDate
    else { throw badRes("Missing challenge fields.") }
    pendingChallenges[id] = (ticket, deviceId, publicKey)
    return CloudActivationChallenge(challengeId: id, matchCode: match, expiresAt: exp)
  }

  public func confirmActivationChallenge(challengeId: String, matchCode: String, slot: Int?)
    async throws -> CloudActivationResult
  {
    if let slot, !(1...3).contains(slot) { throw CloudBridgeError.invalidSlot(slot) }
    guard let ch = pendingChallenges[challengeId] else { throw CloudBridgeError.challengeNotFound }
    if let s = managementSession {
      let body: [String: Any] = ["requestId": challengeId, "match": matchCode, "approve": true]
      let res = try await req("POST", "/v1/activation/confirm", body, .mgmt(s), .actConfirm)
      guard res["approved"]?.boolValue == true else {
        pendingChallenges.removeValue(forKey: challengeId)
        throw CloudBridgeError.matchCodeMismatch
      }
    }
    pendingChallenges.removeValue(forKey: challengeId)
    return try await activate(
      ticket: ch.ticket, slot: slot, deviceId: ch.deviceId, publicKey: ch.pub)
  }

  public func refreshEntitlement(deviceId: String) async throws -> VerifiedEntitlement {
    let devId = try validateDevice(id: deviceId)
    let res = try await req("POST", "/v1/entitlement", [:], try deviceAuth(devId), .ent)
    guard let jwt = res["jwt"]?.stringValue else { throw badRes("Missing jwt.") }
    return try verifyAndPersist(jwt, deviceId: devId)
  }

  public func requestManageLink(deviceId: String) async throws -> URL {
    let devId = try validateDevice(id: deviceId)
    let res = try await req("POST", "/v1/manage/link", [:], try deviceAuth(devId), .manage)
    guard let urlStr = res["url"]?.stringValue, let url = URL(string: urlStr) else {
      throw badRes("Missing /v1/manage/link url.")
    }
    return url
  }

  public func fetchStatus(deviceId: String) async throws -> CloudRemoteStatus {
    let devId = try validateDevice(id: deviceId)
    let res = try await req("POST", "/v1/entitlement", [:], try deviceAuth(devId), .ent)
    guard let jwt = res["jwt"]?.stringValue else { throw badRes("Missing jwt.") }
    let v = try verifyAndPersist(jwt, deviceId: devId)
    let snap = identityStore.snapshot()
    if let s = managementSession {
      let m = try await req("GET", "/v1/manage", nil, .mgmt(s), .manage)
      return try parseManage(m, v: v, jwt: snap.cachedEntitlementJWT, devId: devId)
    }
    let parsedDevices = parseDevices(from: res, currentDeviceId: devId)
    let parsedGrants = parseGrants(from: res)
    let fallback = makeStatus(
      v, devId: devId, slot: snap.selectedSlot, jwt: snap.cachedEntitlementJWT, snap: snap)
    return CloudRemoteStatus(
      licenseId: fallback.licenseId,
      plan: fallback.plan,
      state: fallback.state,
      periodEnd: fallback.periodEnd,
      graceEnd: fallback.graceEnd,
      serverEpoch: fallback.serverEpoch,
      entitlementJWT: fallback.entitlementJWT,
      devices: parsedDevices.isEmpty ? fallback.devices : parsedDevices,
      grants: parsedGrants
    )
  }

  public func listSlots(deviceId: String) async throws -> [CloudSlotSummary] {
    try await fetchStatus(deviceId: deviceId).devices
  }

  public func unbindSlot(deviceId: String, targetDeviceId: String) async throws {
    let devId = try validateDevice(id: deviceId)
    let target = try validateDevice(id: targetDeviceId)
    _ = try await req(
      "DELETE", "/v1/devices/\(target)", nil, try resolveMgmtOrDevice(devId), .unbind,
      idempotent: true)
    if target == devId {
      cachedLicenseId = nil
      try identityStore.updateSnapshot {
        $0.selectedSlot = nil
        $0.entitlementState = nil
        $0.cachedEntitlementJWT = nil
        $0.cloudBridgeEnabled = false
      }
    }
  }

  public func issuePairingCode(deviceId: String) async throws -> CloudPairingRequest {
    let res = try await req(
      "POST", "/v1/pair", [:], try deviceAuth(deviceId), .pair, idempotent: true)
    guard let code = res["pairCode"]?.stringValue, let exp = res["expires"]?.epochDate else {
      throw badRes("Missing pairCode.")
    }
    return CloudPairingRequest(
      requestId: "", pairCode: code, clientId: "", origin: "", requestedSources: [],
      requestsPhotoPreview: false, expiresAt: exp)
  }

  public func confirmPairing(deviceId: String, requestId: String, approved: Bool) async throws {
    let body: [String: Any] = ["requestId": try validateDevice(id: requestId), "approve": approved]
    _ = try await req("POST", "/v1/pair/confirm", body, try deviceAuth(deviceId), .pairConfirm)
  }

  public func listGrants(deviceId: String) async throws -> [CloudAuthorizedGrant] {
    try await fetchStatus(deviceId: deviceId).grants
  }

  public func revokeGrant(deviceId: String, grantId: String) async throws {
    let auth = try resolveMgmtOrDevice(validateDevice(id: deviceId))
    _ = try await req(
      "DELETE", "/v1/grants/\(try validateDevice(id: grantId))", nil, auth, .revoke,
      idempotent: true)
  }

  public func syncRemotePolicy(deviceId: String, policy: MCPPolicySnapshot) async throws -> Int {
    let auth = try deviceAuth(deviceId)
    guard policy.remote.isSubset(of: policy.local),
      !policy.photoPreviewAllowed || policy.local.contains(.photos) || policy.local.contains(.immich)
    else { throw CloudBridgeError.invalidPolicy("Invalid remote/preview policy.") }
    let body: [String: Any] = [
      "policyVersion": policy.policyVersion, "local": policy.local.map(\.rawValue).sorted(),
      "remote": policy.remote.map(\.rawValue).sorted(), "preview": policy.photoPreviewAllowed,
      "gmail": policy.gmailFallbackActive,
    ]
    let ep = EndpointKind.policy(policy.policyVersion, lastKnownPolicyVersion)
    let res = try await req("PUT", "/v1/policy", body, auth, ep, idempotent: true)
    guard let ver = res["policyVersion"]?.intValue, let epoch = res["sessionEpoch"]?.intValue
    else { throw badRes("Missing policy fields.") }
    lastKnownPolicyVersion = max(lastKnownPolicyVersion, Int(ver))
    try identityStore.updateSnapshot { $0.serverEpoch = max($0.serverEpoch, Int(epoch)) }
    return Int(ver)
  }

  public func negotiateTunnel(
    deviceId: String, ephemeralPublicKey: Curve25519.KeyAgreement.PublicKey, policyVersion: Int
  ) async throws -> CloudTunnelCredentials {
    let body: [String: Any] = [
      "key": Base64URLCodec.encode(ephemeralPublicKey.rawRepresentation),
      "policyVersion": max(0, policyVersion),
    ]
    let res = try await req("POST", "/v1/tunnel", body, try deviceAuth(deviceId), .tunnel)
    guard let wss = res["wss"]?.stringValue, let exp = res["expires"]?.epochDate,
      let replyGroup = res["replyGroup"]?.stringValue, let epoch = res["sessionEpoch"]?.intValue,
      (22...64).contains(replyGroup.count)
    else { throw badRes("Invalid tunnel response.") }
    guard let url = URL(string: wss), let scheme = url.scheme?.lowercased(),
      scheme == "wss" || (allowInsecureLocalTunnelURL && scheme == "ws")
    else { throw LiveCloudClientError.insecureTunnelURL(wss) }
    let gwKey: Curve25519.Signing.PublicKey? =
      try res["gatewayPublicKey"]?.stringValue.map { raw in
        guard let d = Base64URLCodec.decode(raw), d.count == 32,
          let k = try? Curve25519.Signing.PublicKey(rawRepresentation: d)
        else { throw badRes("Invalid gatewayPublicKey.") }
        return k
      } ?? gatewayPublicKey
    return CloudTunnelCredentials(
      wssURL: url, expiresAt: exp, replyGroup: replyGroup, sessionEpoch: Int(epoch),
      connectionNonce: res["connectionNonce"]?.stringValue, gatewayPublicKey: gwKey)
  }
}

private enum EndpointKind {
  case bind, bindTkt, actReq, actConfirm, ent, manage, unbind, pair, pairConfirm, revoke, tunnel
  case policy(Int, Int)
}
private enum RequestAuth {
  case device(String, String)
  case mgmt(CloudManagementSession)
}

extension LiveCloudBridgeClient {
  private func bind(
    _ key: String, _ val: String, _ masked: String, _ slot: Int?, _ deviceId: String,
    _ pub: Curve25519.Signing.PublicKey, _ ep: EndpointKind
  ) async throws -> CloudActivationResult {
    try validateDevice(id: deviceId, key: pub, slot: slot)
    let res = try await req(
      "POST", "/v1/devices",
      [key: val, "deviceId": deviceId, "publicKey": Base64URLCodec.encode(pub.rawRepresentation)],
      .device("bind", deviceId), ep, idempotent: true)
    guard let licId = res["licenseId"]?.stringValue, let resDev = res["deviceId"]?.stringValue,
      let assigned = res["slot"]?.intValue, let jwt = res["entitlement"]?["jwt"]?.stringValue
    else { throw badRes("Missing /v1/devices fields.") }
    let v = try verifyAndPersist(jwt, deviceId: resDev, slot: Int(assigned), masked: masked)
    try identityStore.updateSnapshot { snapshot in
      snapshot.trialExpiresAtEpoch = nil
    }
    return CloudActivationResult(
      licenseId: licId, deviceId: resDev, slot: Int(assigned), maskedCode: masked,
      status: makeStatus(v, devId: resDev, slot: Int(assigned), jwt: jwt, snap: nil))
  }

  private func makeStatus(
    _ v: VerifiedEntitlement, devId: String, slot: Int?, jwt: String?, snap: CloudStateSnapshot?
  ) -> CloudRemoteStatus {
    let slots =
      slot.map {
        [
          CloudSlotSummary(
            deviceId: devId, slot: $0, lastSeen: now(), remoteSources: [], isCurrentDevice: true)
        ]
      } ?? []
    return CloudRemoteStatus(
      licenseId: v.licenseId, plan: v.plan, state: v.state,
      periodEnd: snap?.periodEndEpoch.map(Date.epochSeconds) ?? v.effectiveExpiresAt,
      graceEnd: snap?.graceEndEpoch.map(Date.epochSeconds), serverEpoch: v.epoch,
      entitlementJWT: jwt, devices: slots, grants: [])
  }

  private func verifyAndPersist(
    _ jwt: String, deviceId: String, slot: Int? = nil, masked: String? = nil
  ) throws -> VerifiedEntitlement {
    let v = try entitlementVerifier.verify(
      jwt, expectedThumbprint: try identityStore.jwkThumbprint(), expectedDeviceId: deviceId,
      now: now())
    cachedLicenseId = v.licenseId
    try identityStore.updateSnapshot {
      $0.deviceId = v.deviceId
      $0.plan = v.plan
      $0.entitlementState = v.state
      $0.cachedEntitlementJWT = jwt
      $0.serverEpoch = v.epoch
      if let slot { $0.selectedSlot = slot }
      if let masked { $0.maskedCode = masked }
    }
    return v
  }

  private func req(
    _ method: String, _ path: String, _ body: [String: Any]?, _ auth: RequestAuth,
    _ ep: EndpointKind, idempotent: Bool = false
  ) async throws -> MCPJSONValue {
    guard let url = URL(string: path, relativeTo: baseURL)?.absoluteURL else {
      throw LiveCloudClientError.invalidBaseURL
    }
    let data = try body.map {
      try JSONSerialization.data(
        withJSONObject: $0, options: [.sortedKeys, .withoutEscapingSlashes])
    }
    var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
    req.httpMethod = method
    req.httpBody = data
    if data != nil { req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
    if idempotent {
      req.setValue(UUID().uuidString.lowercased(), forHTTPHeaderField: "Idempotency-Key")
    }
    switch auth {
    case .device(let sub, let devId):
      let d = data ?? Data()
      let p = try identityStore.signMacProof(
        sub: sub, aud: proofAudience, method: method, path: path, body: d, deviceId: devId)
      req.setValue(p, forHTTPHeaderField: "Mac-Proof")
    case .mgmt(let s):
      req.setValue(s.siteOrigin, forHTTPHeaderField: "Origin")
      req.setValue("__Host-mr=\(s.cookieValue)", forHTTPHeaderField: "Cookie")
      req.setValue(s.csrfToken, forHTTPHeaderField: "X-CSRF-Token")
    }
    let res = try await transport.send(req)
    guard (200...299).contains(res.statusCode) else { throw mapHTTPError(res, endpoint: ep) }
    if res.body.isEmpty { return .null }
    guard let parsed = try? MCPJSONValue.parse(res.body, rejectDuplicateKeys: true) else {
      throw badRes("Malformed JSON payload.")
    }
    return parsed
  }

  private func badRes(_ msg: String) -> Error { LiveCloudClientError.invalidResponse(msg) }

  private func parseDevices(from payload: MCPJSONValue, currentDeviceId: String)
    -> [CloudSlotSummary]
  {
    (payload["devices"]?.arrayValue ?? []).compactMap { x -> CloudSlotSummary? in
      guard let id = x["deviceId"]?.stringValue, let s = x["slot"]?.intValue else { return nil }
      return .init(
        deviceId: id, slot: Int(s), lastSeen: x["lastSeen"]?.epochDate,
        remoteSources: x["remote"]?.sourceSet ?? [], isCurrentDevice: id == currentDeviceId)
    }
  }

  private func parseGrants(from payload: MCPJSONValue) -> [CloudAuthorizedGrant] {
    (payload["grants"]?.arrayValue ?? []).compactMap { x -> CloudAuthorizedGrant? in
      guard let gid = x["grantId"]?.stringValue, let cid = x["clientId"]?.stringValue,
        let cn = x["clientName"]?.stringValue, let did = x["deviceId"]?.stringValue,
        let sc = x["scope"]?.stringValue, let exp = x["expires"]?.epochDate
      else { return nil }
      let statusStr = x["status"]?.stringValue
      let revokedDate = x["revoked"]?.epochDate
      return .init(
        grantId: gid,
        clientId: cid,
        clientName: cn,
        pairCodeMask: x["pairCodeMask"]?.stringValue,
        deviceId: did,
        sources: x["sources"]?.sourceSet ?? [],
        allowsPhotoPreview: sc.contains("media:preview"),
        createdAt: x["created"]?.epochDate,
        expiresAt: exp,
        revokedAt: revokedDate,
        isRevoked: statusStr == "revoked" || revokedDate != nil
      )
    }
  }

  private func parseManage(_ m: MCPJSONValue, v: VerifiedEntitlement, jwt: String?, devId: String)
    throws -> CloudRemoteStatus
  {
    guard let plan = m["plan"]?.stringValue,
      let st = m["state"]?.stringValue.flatMap(CloudEntitlementState.init),
      let end = m["periodEnd"]?.epochDate
    else { throw badRes("Invalid /v1/manage payload.") }
    let slots = parseDevices(from: m, currentDeviceId: devId)
    let grants = parseGrants(from: m)
    return .init(
      licenseId: v.licenseId, plan: CloudPlan(rawValue: plan), state: st, periodEnd: end,
      graceEnd: m["graceEnd"]?.epochDate, serverEpoch: v.epoch, entitlementJWT: jwt, devices: slots,
      grants: grants)
  }

  private func deviceAuth(_ deviceId: String) throws -> RequestAuth {
    .device(try resolveLicenseID(), try validateDevice(id: deviceId))
  }

  private func resolveMgmtOrDevice(_ deviceId: String) throws -> RequestAuth {
    try managementSession.map { .mgmt($0) } ?? .device(resolveLicenseID(), deviceId)
  }

  private func resolveLicenseID() throws -> String {
    if let cachedLicenseId, Self.isLowercaseUUID(cachedLicenseId) { return cachedLicenseId }
    if let jwt = identityStore.snapshot().cachedEntitlementJWT,
      let jkt = try? identityStore.jwkThumbprint(),
      let v = try? entitlementVerifier.verify(jwt, expectedThumbprint: jkt, now: now())
    {
      cachedLicenseId = v.licenseId
      return v.licenseId
    }
    throw LiveCloudClientError.missingLicenseContext
  }

  @discardableResult
  private func validateDevice(
    id: String, key: Curve25519.Signing.PublicKey? = nil, slot: Int? = nil
  ) throws -> String {
    if let slot, !(1...3).contains(slot) { throw CloudBridgeError.invalidSlot(slot) }
    guard Self.isLowercaseUUID(id) else { throw LiveCloudClientError.invalidDeviceID(id) }
    if let key, try identityStore.publicKey().rawRepresentation != key.rawRepresentation {
      throw DeviceIdentityError.invalidPublicKey
    }
    return id
  }

  private func mapHTTPError(_ res: CloudHTTPResponse, endpoint ep: EndpointKind) -> Error {
    typealias E = CloudBridgeError
    typealias LE = LiveCloudClientError
    let code = (try? MCPJSONValue.parse(res.body))?["error"]?.stringValue
    let retry = res.headerValue(for: "Retry-After").flatMap(Int.init)
    switch (res.statusCode, ep) {
    case (400, .policy): return E.invalidPolicy("Server rejected policy.")
    case (401, .bindTkt), (401, .actReq), (410, .bindTkt), (410, .actReq): return E.invalidTicket
    case (401, _): return E.invalidCredentials
    case (403, .actConfirm): return E.matchCodeMismatch
    case (403, .bindTkt):
      return LE.invalidResponse(
        "Activation link requires browser confirmation — paste your MRLY license code from the checkout page instead."
      )
    case (403, _): return E.licenseNotActive(identityStore.snapshot().entitlementState ?? .paused)
    case (404, .actConfirm): return E.challengeNotFound
    case (404, .pairConfirm): return E.pairingNotFound
    case (404, .revoke): return E.grantNotFound
    case (404, _): return E.deviceNotBound
    case (409, _) where code == "seat_limit": return E.seatLimitReached
    case (409, .policy(let g, let k)): return E.stalePolicyVersion(expectedGreaterThan: k, got: g)
    case (409, .bind), (409, .bindTkt): return E.slotOccupied(0)
    case (410, .actConfirm): return E.challengeExpired
    case (410, .pairConfirm): return E.pairingExpired
    case (429, _): return LE.rateLimited(retryAfterSeconds: retry)
    default: return LE.httpError(statusCode: res.statusCode, code: code, retryAfterSeconds: retry)
    }
  }

  static func isLowercaseUUID(_ value: String) -> Bool {
    value.count == 36 && UUID(uuidString: value)?.uuidString.lowercased() == value
  }
}

extension MCPJSONValue {
  fileprivate var epochDate: Date? { intValue.map(Date.epochSeconds) }
  fileprivate var sourceSet: Set<MCPSource> {
    Set((arrayValue ?? []).compactMap { $0.stringValue.flatMap(MCPSource.init) })
  }
}

extension Date {
  fileprivate static func epochSeconds(_ s: Int64) -> Date {
    .init(timeIntervalSince1970: Double(s))
  }
}
