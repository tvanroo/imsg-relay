import Foundation
import RelayReadModel

/// Parsed exclusively from the authenticated, decrypted gateway payload.
/// Tool arguments and client metadata never participate in caller selection.
struct CloudCallPermissions: Sendable {
  let caller: MCPCallerKind
  let budget: Duration

  static func decode(_ payload: [String: MCPJSONValue], deviceID: String) -> Self? {
    guard let grant = payload["grantId"]?.stringValue, !grant.isEmpty, grant.utf8.count <= 128,
      let sources = try? CloudGrantConsent.sourceSet(payload["sources"]),
      let preview = previewScope(payload["scope"])
    else { return nil }

    switch payload["catalogRevision"] {
    case nil, .int(1):
      guard !sources.contains(where: \.isExpanded),
        payload["contentSources"] == nil, payload["grantRevision"] == nil,
        payload["timeoutMs"] == nil
      else { return nil }
      return Self(
        caller: .remote(
          grantID: grant, approvedSources: sources, previewAllowed: preview, deviceID: deviceID),
        budget: .milliseconds(900))
    case .int(2):
      guard LiveCloudBridgeClient.isLowercaseUUID(grant),
        LiveCloudBridgeClient.isLowercaseUUID(deviceID),
        payload["scope"]?.stringValue != nil,
        let revision = payload["grantRevision"]?.intValue,
        (1...MCPToolCatalog.maxIntegerValue).contains(revision),
        let content = try? CloudGrantConsent.sourceSet(payload["contentSources"]),
        content.isSubset(of: sources), content.allSatisfy(\.isExpanded),
        let milliseconds = payload["timeoutMs"]?.intValue, (1...900).contains(milliseconds)
      else { return nil }
      return Self(
        caller: .remote(
          grantID: grant, approvedSources: sources, previewAllowed: preview, deviceID: deviceID,
          contentSources: content, catalogRevision: .expanded, grantRevision: Int(revision)),
        budget: .milliseconds(milliseconds))
    default:
      return nil
    }
  }

  static func previewScope(_ value: MCPJSONValue?) -> Bool? {
    switch value {
    case .string("mcp:read"), .array([.string("mcp:read")]): return false
    case .string("mcp:read media:preview"),
      .array([.string("mcp:read"), .string("media:preview")]):
      return true
    default: return nil
    }
  }
}
