import Foundation
import RelayReadModel

/// Initial permissions for a single direct connection. Messaging never grants source access.
/// OAuth clients instead use the separate approval screen in the browser.
public struct CloudDirectAccess: Equatable, Sendable {
  public let sources: Set<MCPSource>
  public let preview: Bool

  public let assistantSend: Bool
  public let assistantReceive: Bool

  public init(
    sources: Set<MCPSource>, preview: Bool,
    assistantSend: Bool = false, assistantReceive: Bool = false
  ) {
    self.sources = sources
    self.preview = preview
    self.assistantSend = assistantSend
    self.assistantReceive = assistantReceive
  }

  func validate() throws {
    guard sources.isSubset(of: MCPCatalogRevision.legacy.sources),
      !preview || !sources.isDisjoint(with: [.photos, .immich])
    else { throw CloudBridgeError.invalidPolicy("Invalid direct pairing permissions.") }
  }

  private var names: [String] { sources.map(\.rawValue).sorted() }

  var requestBody: [String: Any] {
    var body: [String: Any] = ["sources": names, "preview": preview]
    if assistantSend { body["assistantSend"] = true }
    if assistantReceive { body["assistantReceive"] = true }
    return body
  }

  func pairingBody(oneTime: Bool, supportsAssistantMessaging: Bool) throws -> [String: Any] {
    try validate()
    if !supportsAssistantMessaging && (assistantSend || assistantReceive) {
      throw CloudBridgeError.invalidPolicy("Assistant messaging is unavailable on this Mac.")
    }
    var body: [String: Any] = ["directAccess": requestBody]
    if oneTime { body["oneTime"] = true }
    return body
  }

  func verify(_ response: MCPJSONValue, code: String, oneTime: Bool = false) throws {
    // Old services can ignore fields on /pair. Never expose a code that can
    // be redeemed without the exact permissions selected on this Mac.
    let expected = try MCPJSONValue.parse(JSONSerialization.data(withJSONObject: requestBody))
    guard response["directAccess"] == expected else {
      throw LiveCloudClientError.invalidResponse("Cloud Bridge did not confirm direct access.")
    }
    if oneTime {
      // A legacy bearer must never be copied into a single-use setup prompt.
      guard response["oneTime"] == .bool(true), code.utf8.count == 19,
        code.range(of: #"\Amrx1(-[a-z0-9]{4}){3}\z"#, options: .regularExpression) != nil
      else {
        throw LiveCloudClientError.invalidResponse(
          "Cloud Bridge did not confirm a single-use code.")
      }
      return
    }
    // The service reserves codes containing 0 or 1 for legacy scoped pairings.
    guard response["oneTime"] == nil || response["oneTime"] == .bool(false),
      code.utf8.count == 14,
      code.range(of: "^[a-z0-9]{4}(-[a-z0-9]{4}){2}$", options: .regularExpression) != nil,
      code.contains("0") || code.contains("1")
    else {
      throw LiveCloudClientError.invalidResponse("Cloud Bridge did not confirm direct access.")
    }
  }
}

extension CloudPairingRequest {
  init(
    response: MCPJSONValue, directAccess: CloudDirectAccess? = nil, oneTime: Bool = false,
    now: Date = Date()
  ) throws {
    guard let code = response["pairCode"]?.stringValue, let expiry = response["expires"]?.epochDate
    else { throw LiveCloudClientError.invalidResponse("Missing pairCode.") }
    if oneTime && (directAccess == nil || expiry <= now) {
      throw LiveCloudClientError.invalidResponse("Request a new single-use code in Cloud Bridge.")
    }
    try directAccess?.verify(response, code: code, oneTime: oneTime)
    self.init(
      requestId: "", pairCode: code, clientId: "", origin: "",
      requestedSources: directAccess?.sources ?? [],
      requestsPhotoPreview: directAccess?.preview ?? false,
      expiresAt: expiry, requestsAssistantSend: directAccess?.assistantSend ?? false,
      requestsAssistantReceive: directAccess?.assistantReceive ?? false, oneTime: oneTime)
  }
}

extension LiveCloudBridgeClient {
  public func issuePairingCode(deviceId: String, directAccess: CloudDirectAccess)
    async throws -> CloudPairingRequest
  {
    try await issuePairingCode(deviceId: deviceId, directAccess: directAccess, oneTime: false)
  }
}
