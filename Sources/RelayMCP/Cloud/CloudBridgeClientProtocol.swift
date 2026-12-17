import CryptoKit
import Foundation
import RelayCore
import RelayReadModel

// MARK: - Deep Link Parsing

public enum CloudDeepLinkError: Error, Equatable, Sendable, LocalizedError {
  case invalidScheme
  case invalidHost
  case unexpectedPath
  case unexpectedAuthorityComponent
  case fragmentNotAllowed
  case invalidQueryParameters
  case emptyCode
  case codeTooLong(Int)
  case illegalCharacters
  case durableCodeNotAllowed

  public var errorDescription: String? {
    switch self {
    case .invalidScheme:
      return "Activation URL must use the 'mac-relay' scheme."
    case .invalidHost:
      return "Activation URL host must be 'activate'."
    case .unexpectedPath:
      return "Activation URL must not include a path."
    case .unexpectedAuthorityComponent:
      return "Activation URL must not include userinfo or port."
    case .fragmentNotAllowed:
      return "Activation URL must not contain a fragment."
    case .invalidQueryParameters:
      return "Activation URL must contain exactly one 'code' query parameter."
    case .emptyCode:
      return "Activation code must not be empty."
    case .codeTooLong(let length):
      return "Activation code length \(length) exceeds 256 characters."
    case .illegalCharacters:
      return "Activation code contains whitespace or control characters."
    case .durableCodeNotAllowed:
      return "Durable MRLY license codes are forbidden in activation URLs."
    }
  }
}

public enum CloudDeepLinkParser {
  public static let expectedScheme = "mac-relay"
  public static let expectedHost = "activate"
  public static let maxCodeLength = 256

  public static func parse(_ url: URL) -> Result<String, CloudDeepLinkError> {
    if url.absoluteString.contains("#") {
      return .failure(.fragmentNotAllowed)
    }
    guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
      return .failure(.invalidScheme)
    }
    guard components.scheme?.lowercased() == expectedScheme else {
      return .failure(.invalidScheme)
    }
    guard components.user == nil, components.password == nil, components.port == nil else {
      return .failure(.unexpectedAuthorityComponent)
    }
    guard components.host?.lowercased() == expectedHost else {
      return .failure(.invalidHost)
    }
    guard components.path.isEmpty else {
      return .failure(.unexpectedPath)
    }
    guard components.fragment == nil else {
      return .failure(.fragmentNotAllowed)
    }
    guard let items = components.queryItems,
      items.count == 1,
      items[0].name == "code",
      let code = items[0].value
    else {
      return .failure(.invalidQueryParameters)
    }
    guard !code.isEmpty else {
      return .failure(.emptyCode)
    }
    guard code.count <= maxCodeLength else {
      return .failure(.codeTooLong(code.count))
    }
    let hasControlOrSpace = code.unicodeScalars.contains { scalar in
      CharacterSet.whitespacesAndNewlines.contains(scalar)
        || CharacterSet.controlCharacters.contains(scalar)
    }
    guard !hasControlOrSpace else {
      return .failure(.illegalCharacters)
    }
    if code.uppercased().hasPrefix(CrockfordLicenseCode.prefix) {
      return .failure(.durableCodeNotAllowed)
    }
    return .success(code)
  }
}

// MARK: - Cloud Bridge Models

public struct CloudActivationChallenge: Equatable, Sendable {
  public let challengeId: String
  public let matchCode: String
  public let expiresAt: Date

  public init(challengeId: String, matchCode: String, expiresAt: Date) {
    self.challengeId = challengeId
    self.matchCode = matchCode
    self.expiresAt = expiresAt
  }
}

public struct CloudSlotSummary: Equatable, Sendable {
  public let deviceId: String
  public let slot: Int
  public let lastSeen: Date?
  public let remoteSources: Set<MCPSource>
  public let remoteContentSources: Set<MCPSource>
  public let catalogRevision: Int
  public let isCurrentDevice: Bool

  public init(
    deviceId: String,
    slot: Int,
    lastSeen: Date?,
    remoteSources: Set<MCPSource>,
    isCurrentDevice: Bool,
    remoteContentSources: Set<MCPSource> = [],
    catalogRevision: Int = 1
  ) {
    self.deviceId = deviceId
    self.slot = slot
    self.lastSeen = lastSeen
    self.remoteSources = remoteSources
    self.isCurrentDevice = isCurrentDevice
    self.remoteContentSources = remoteContentSources
    self.catalogRevision = catalogRevision
  }
}

public struct CloudAuthorizedGrant: Equatable, Sendable {
  public let grantId: String
  public let clientId: String
  public let clientName: String
  public let pairCodeMask: String?
  public let deviceId: String
  public let sources: Set<MCPSource>
  public let allowsPhotoPreview: Bool
  public let allowsAssistantSend: Bool
  public let allowsAssistantReceive: Bool
  public let createdAt: Date?
  public let expiresAt: Date
  public let revokedAt: Date?
  public let isRevoked: Bool
  public let grantRevision: Int
  public let catalogRevision: Int
  public let contentSources: Set<MCPSource>
  public let requestedSources: Set<MCPSource>
  public let requestedContentSources: Set<MCPSource>
  public let pendingApproval: Bool

  public func isActive(on deviceId: String, at date: Date) -> Bool {
    self.deviceId == deviceId && !isRevoked && revokedAt == nil && expiresAt > date
  }

  public init(
    grantId: String,
    clientId: String,
    clientName: String,
    pairCodeMask: String? = nil,
    deviceId: String,
    sources: Set<MCPSource>,
    allowsPhotoPreview: Bool,
    createdAt: Date? = nil,
    expiresAt: Date,
    revokedAt: Date? = nil,
    isRevoked: Bool = false,
    grantRevision: Int = 1,
    catalogRevision: Int = 1,
    contentSources: Set<MCPSource> = [],
    requestedSources: Set<MCPSource>? = nil,
    requestedContentSources: Set<MCPSource> = [],
    pendingApproval: Bool = false,
    allowsAssistantSend: Bool = false, allowsAssistantReceive: Bool = false
  ) {
    self.grantId = grantId
    self.clientId = clientId
    self.clientName = clientName
    self.pairCodeMask = pairCodeMask
    self.deviceId = deviceId
    self.sources = sources
    self.allowsPhotoPreview = allowsPhotoPreview
    self.createdAt = createdAt
    self.expiresAt = expiresAt
    self.revokedAt = revokedAt
    self.isRevoked = isRevoked
    self.grantRevision = grantRevision
    self.catalogRevision = catalogRevision
    self.contentSources = contentSources
    self.requestedSources = requestedSources ?? sources
    self.requestedContentSources = requestedContentSources
    self.pendingApproval = pendingApproval
    let supportsMessaging = catalogRevision == MCPCatalogRevision.expanded.rawValue
    self.allowsAssistantSend = supportsMessaging && allowsAssistantSend
    self.allowsAssistantReceive = supportsMessaging && allowsAssistantReceive
  }
}

public struct CloudRemoteStatus: Equatable, Sendable {
  public let licenseId: String
  public let plan: CloudPlan
  public let state: CloudEntitlementState
  public let periodEnd: Date
  public let graceEnd: Date?
  public let serverEpoch: Int
  public let entitlementJWT: String?
  public let devices: [CloudSlotSummary]
  public let grants: [CloudAuthorizedGrant]

  public init(
    licenseId: String,
    plan: CloudPlan,
    state: CloudEntitlementState,
    periodEnd: Date,
    graceEnd: Date?,
    serverEpoch: Int,
    entitlementJWT: String?,
    devices: [CloudSlotSummary],
    grants: [CloudAuthorizedGrant]
  ) {
    self.licenseId = licenseId
    self.plan = plan
    self.state = state
    self.periodEnd = periodEnd
    self.graceEnd = graceEnd
    self.serverEpoch = serverEpoch
    self.entitlementJWT = entitlementJWT
    self.devices = devices
    self.grants = grants
  }
}

public struct CloudPairingRequest: Equatable, Sendable {
  public let requestId: String
  public let pairCode: String
  public let clientId: String
  public let origin: String
  public let requestedSources: Set<MCPSource>
  public let requestsPhotoPreview: Bool
  public let requestsAssistantSend: Bool
  public let requestsAssistantReceive: Bool
  public let oneTime: Bool
  public let expiresAt: Date

  public init(
    requestId: String,
    pairCode: String,
    clientId: String,
    origin: String,
    requestedSources: Set<MCPSource>,
    requestsPhotoPreview: Bool,
    expiresAt: Date,
    requestsAssistantSend: Bool = false, requestsAssistantReceive: Bool = false,
    oneTime: Bool = false
  ) {
    self.requestId = requestId
    self.pairCode = pairCode
    self.clientId = clientId
    self.origin = origin
    self.requestedSources = requestedSources
    self.requestsPhotoPreview = requestsPhotoPreview
    self.requestsAssistantSend = requestsAssistantSend
    self.requestsAssistantReceive = requestsAssistantReceive
    self.oneTime = oneTime
    self.expiresAt = expiresAt
  }
}

public struct CloudActivationResult: Equatable, Sendable {
  public let licenseId: String
  public let deviceId: String
  public let slot: Int
  public let maskedCode: String
  public let status: CloudRemoteStatus
  public let trialExpiresAt: Date?

  public init(
    licenseId: String,
    deviceId: String,
    slot: Int,
    maskedCode: String,
    status: CloudRemoteStatus,
    trialExpiresAt: Date? = nil
  ) {
    self.licenseId = licenseId
    self.deviceId = deviceId
    self.slot = slot
    self.maskedCode = maskedCode
    self.status = status
    self.trialExpiresAt = trialExpiresAt
  }
}

public enum CloudBridgeError: Error, Equatable, Sendable, LocalizedError {
  case invalidCredentials
  case invalidTicket
  case challengeNotFound
  case challengeExpired
  case matchCodeMismatch
  case deviceNotBound
  case invalidSlot(Int)
  case slotOccupied(Int)
  case seatLimitReached
  case pairingNotFound
  case pairingExpired
  case grantNotFound
  case staleGrantRevision
  case invalidPolicy(String)
  case stalePolicyVersion(expectedGreaterThan: Int, got: Int)
  case licenseNotActive(CloudEntitlementState)

  public var errorDescription: String? {
    switch self {
    case .invalidCredentials:
      return "License credentials are invalid."
    case .invalidTicket:
      return "Activation ticket is invalid or already consumed."
    case .challengeNotFound:
      return "Activation challenge does not exist."
    case .challengeExpired:
      return "Activation challenge has expired."
    case .matchCodeMismatch:
      return "Six-digit confirmation match code did not match."
    case .deviceNotBound:
      return "This Mac is not bound to an active license slot."
    case .invalidSlot(let slot):
      return "Slot must be 1...3 (got \(slot))."
    case .slotOccupied(let slot):
      return "Slot \(slot) is already occupied by another Mac."
    case .seatLimitReached:
      return "All 3 device slots are occupied; unbind an existing Mac first."
    case .pairingNotFound:
      return "Pairing request not found."
    case .pairingExpired:
      return "Pairing request has expired."
    case .grantNotFound:
      return "This assistant connection is no longer available."
    case .staleGrantRevision:
      return "This assistant’s access changed. Refresh the connection before saving again."
    case .invalidPolicy(let reason):
      return "Remote policy validation failed: \(reason)"
    case .stalePolicyVersion(let expected, let got):
      return "Policy version \(got) must be strictly greater than \(expected)."
    case .licenseNotActive(let state):
      return "Cloud entitlement state '\(state.rawValue)' does not permit this operation."
    }
  }
}

// MARK: - HTTP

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

// MARK: - Protocol

public protocol CloudBridgeClientProtocol: Sendable {
  func activate(
    licenseCode: CrockfordLicenseCode,
    slot: Int?,
    deviceId: String,
    publicKey: Curve25519.Signing.PublicKey
  ) async throws -> CloudActivationResult

  func activate(
    ticket: String,
    slot: Int?,
    deviceId: String,
    publicKey: Curve25519.Signing.PublicKey
  ) async throws -> CloudActivationResult

  func startTrial(
    deviceId: String,
    publicKey: Curve25519.Signing.PublicKey
  ) async throws -> CloudActivationResult

  func requestActivationChallenge(
    ticket: String,
    deviceId: String,
    publicKey: Curve25519.Signing.PublicKey
  ) async throws -> CloudActivationChallenge

  func confirmActivationChallenge(
    challengeId: String,
    matchCode: String,
    slot: Int?
  ) async throws -> CloudActivationResult

  func fetchStatus(deviceId: String) async throws -> CloudRemoteStatus
  func listSlots(deviceId: String) async throws -> [CloudSlotSummary]
  func unbindSlot(deviceId: String, targetDeviceId: String) async throws
  func issuePairingCode(deviceId: String) async throws -> CloudPairingRequest
  func issuePairingCode(deviceId: String, directAccess: CloudDirectAccess) async throws
    -> CloudPairingRequest
  func issuePairingCode(deviceId: String, directAccess: CloudDirectAccess, oneTime: Bool)
    async throws -> CloudPairingRequest
  func confirmPairing(deviceId: String, requestId: String, approved: Bool) async throws
  func listGrants(deviceId: String) async throws -> [CloudAuthorizedGrant]
  func updateGrant(
    deviceId: String, grantId: String, grantRevision: Int, catalogRevision: Int,
    sources: Set<MCPSource>, contentSources: Set<MCPSource>
  ) async throws -> CloudAuthorizedGrant
  func updateGrant(
    deviceId: String, grantId: String, grantRevision: Int, catalogRevision: Int,
    sources: Set<MCPSource>, contentSources: Set<MCPSource>, approveAdditionalSources: Bool
  ) async throws -> CloudAuthorizedGrant
  func revokeGrant(deviceId: String, grantId: String) async throws
  func syncRemotePolicy(deviceId: String, policy: MCPPolicySnapshot) async throws -> Int
  func requestManageLink(deviceId: String) async throws -> URL
}

extension CloudBridgeClientProtocol {
  public func issuePairingCode(deviceId: String, directAccess: CloudDirectAccess, oneTime: Bool)
    async throws -> CloudPairingRequest
  {
    guard !oneTime else {
      throw CloudBridgeError.invalidPolicy("This client cannot issue a single-use pairing code.")
    }
    return try await issuePairingCode(deviceId: deviceId, directAccess: directAccess)
  }

  public func updateGrant(
    deviceId: String, grantId: String, grantRevision: Int, catalogRevision: Int,
    sources: Set<MCPSource>, contentSources: Set<MCPSource>, approveAdditionalSources: Bool
  ) async throws -> CloudAuthorizedGrant {
    guard !approveAdditionalSources else {
      throw CloudBridgeError.invalidPolicy("This connection cannot accept additional sources.")
    }
    return try await updateGrant(
      deviceId: deviceId, grantId: grantId, grantRevision: grantRevision,
      catalogRevision: catalogRevision, sources: sources, contentSources: contentSources)
  }

  public func requestManageLink(deviceId: String) async throws -> URL {
    URL(string: "https://mac-relay.com/manage")!
  }
}
