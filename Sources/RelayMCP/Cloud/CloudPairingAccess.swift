import Foundation
import RelayReadModel

public struct CloudPairingAccess: Sendable, Equatable {
  public let sources: Set<MCPSource>
  public let contentSources: Set<MCPSource>
  public let preview: Bool
  public let assistantSend: Bool
  public let assistantReceive: Bool

  public init(
    sources: Set<MCPSource>, contentSources: Set<MCPSource>, preview: Bool,
    assistantSend: Bool, assistantReceive: Bool
  ) {
    self.sources = sources
    self.contentSources = contentSources
    self.preview = preview
    self.assistantSend = assistantSend
    self.assistantReceive = assistantReceive
  }

  var body: [String: Any] {
    [
      "sources": sources.map(\.rawValue).sorted(),
      "contentSources": contentSources.map(\.rawValue).sorted(),
      "preview": preview, "assistantSend": assistantSend, "assistantReceive": assistantReceive,
    ]
  }
}

extension CloudBridgeClientProtocol {
  public func approvePairing(deviceId: String, requestId: String, access: CloudPairingAccess)
    async throws -> String
  {
    throw CloudBridgeError.invalidPolicy("This service cannot confirm assistant access.")
  }
}

public struct CloudPairingRequest: Equatable, Sendable {
  public let grantId: String?
  /// OAuth display hint only. Never an identity, permission or routing key.
  public let clientName: String?
  public let setupReference: String?
  public let requestedContentSources: Set<MCPSource>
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
    oneTime: Bool = false, grantId: String? = nil, requestedContentSources: Set<MCPSource> = [],
    setupReference: String? = nil, clientName: String? = nil
  ) {
    self.clientName = clientName
    self.grantId = grantId
    self.setupReference = setupReference
    self.requestedContentSources = requestedContentSources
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

extension CloudPairingRequest {
  static func accessMetadata(_ root: [String: MCPJSONValue], sources: Set<MCPSource>) throws -> (
    String?, Set<MCPSource>
  ) {
    let grant = root["grantId"]?.stringValue
    if let reference = root["setupReference"] {
      guard grant != nil, let value = reference.stringValue, value.utf8.count == 64,
        value.wholeMatch(of: /[a-f0-9]{64}/) != nil
      else { throw CloudTunnelError.invalidCallPayload("Invalid setup reference.") }
    }
    let content = try CloudGrantConsent.sourceSet(root["contentSources"] ?? .array([]))
    guard
      root["grantId"] == nil
        || (grant.map(LiveCloudBridgeClient.isLowercaseUUID) == true
          && root["sources"] != nil && root["contentSources"] != nil),
      content.isSubset(of: sources), content.allSatisfy(\.isExpanded)
    else { throw CloudTunnelError.invalidCallPayload("Invalid access request.") }
    return (grant, content)
  }
}

extension LiveCloudBridgeClient {
  public func approvePairing(deviceId: String, requestId: String, access: CloudPairingAccess)
    async throws -> String
  {
    let result = try await sendPairDecision(deviceId, requestId, approved: true, access: access)
    guard let grant = result["grantId"]?.stringValue, Self.isLowercaseUUID(grant)
    else { throw LiveCloudClientError.invalidResponse("The pairing grant was not confirmed.") }
    return grant
  }

  public func confirmPairing(deviceId: String, requestId: String, approved: Bool) async throws {
    _ = try await sendPairDecision(deviceId, requestId, approved: approved, access: nil)
  }
}
