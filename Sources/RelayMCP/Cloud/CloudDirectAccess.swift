import Foundation
import RelayReadModel

/// Initial reads for a single direct connection. Empty means no access.
/// OAuth clients instead use the separate approval screen in the browser.
public struct CloudDirectAccess: Equatable, Sendable {
  public let sources: Set<MCPSource>
  public let preview: Bool

  public init(sources: Set<MCPSource>, preview: Bool) {
    self.sources = sources
    self.preview = preview
  }

  func validate() throws {
    guard sources.isSubset(of: MCPCatalogRevision.legacy.sources),
      !preview || !sources.isDisjoint(with: [.photos, .immich])
    else { throw CloudBridgeError.invalidPolicy("Invalid direct pairing permissions.") }
  }

  private var names: [String] { sources.map(\.rawValue).sorted() }

  var requestBody: [String: Any] { ["sources": names, "preview": preview] }

  func verify(_ response: MCPJSONValue, code: String) throws {
    // Old services can ignore fields on /pair. Never expose a code that can
    // be redeemed without the exact permissions selected on this Mac.
    // The service reserves codes containing 0 or 1 for scoped pairings.
    let expected = MCPJSONValue.object([
      "sources": .array(names.map(MCPJSONValue.string)), "preview": .bool(preview),
    ])
    guard response["directAccess"] == expected,
      code.utf8.count == 14,
      code.range(of: "^[a-z0-9]{4}(-[a-z0-9]{4}){2}$", options: .regularExpression) != nil,
      code.contains("0") || code.contains("1")
    else {
      throw LiveCloudClientError.invalidResponse("Cloud Bridge did not confirm direct access.")
    }
  }
}

extension CloudPairingRequest {
  init(response: MCPJSONValue, directAccess: CloudDirectAccess? = nil) throws {
    guard let code = response["pairCode"]?.stringValue, let expiry = response["expires"]?.epochDate
    else { throw LiveCloudClientError.invalidResponse("Missing pairCode.") }
    try directAccess?.verify(response, code: code)
    self.init(
      requestId: "", pairCode: code, clientId: "", origin: "",
      requestedSources: directAccess?.sources ?? [],
      requestsPhotoPreview: directAccess?.preview ?? false,
      expiresAt: expiry)
  }
}
