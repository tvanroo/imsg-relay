import Foundation
import RelayReadModel

/// Parsed exclusively from the authenticated, decrypted gateway payload.
/// Tool arguments and client metadata never participate in caller selection.
struct CloudCallPermissions: Sendable {
  let caller: MCPCallerKind
  let budget: Duration
  let canSendMail: Bool
  let canReceiveMail: Bool

  static func decode(_ payload: [String: MCPJSONValue], deviceID: String) -> Self? {
    guard let grant = payload["grantId"]?.stringValue, !grant.isEmpty, grant.utf8.count <= 128,
      let sources = try? CloudGrantConsent.sourceSet(payload["sources"]),
      let scope = CloudAssistantScope(payload["scope"])
    else { return nil }

    switch payload["catalogRevision"] {
    case nil, .int(1):
      guard !scope.messaging, !sources.contains(where: \.isExpanded),
        payload["contentSources"] == nil, payload["grantRevision"] == nil,
        payload["timeoutMs"] == nil
      else { return nil }
      return Self(
        caller: .remote(
          grantID: grant, approvedSources: sources, previewAllowed: scope.preview,
          deviceID: deviceID),
        budget: .milliseconds(900), canSendMail: false, canReceiveMail: false)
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
          grantID: grant, approvedSources: sources, previewAllowed: scope.preview,
          deviceID: deviceID,
          contentSources: content, catalogRevision: .expanded, grantRevision: Int(revision)),
        budget: .milliseconds(milliseconds), canSendMail: scope.send, canReceiveMail: scope.receive)
    default:
      return nil
    }
  }
}

/// Accept only canonical scopes. In particular, do not infer messaging rights from a read
/// permission, a client-provided tool argument, or the presence of another assistant.
struct CloudAssistantScope: Sendable {
  let preview: Bool
  let send: Bool
  let receive: Bool
  var messaging: Bool { send || receive }

  init?(_ value: MCPJSONValue?) {
    let names: [String]
    switch value {
    case .string(let raw):
      guard raw.utf8.count <= 64 else { return nil }
      names = raw.components(separatedBy: " ")
    case .array(let parts):
      guard parts.count <= 4 else { return nil }
      names = parts.compactMap(\.stringValue)
      guard names.count == parts.count else { return nil }
    default: return nil
    }
    preview = names.contains("media:preview")
    send = names.contains("assistant:send")
    receive = names.contains("assistant:receive")
    var expected = ["mcp:read"]
    if preview { expected.append("media:preview") }
    if send { expected.append("assistant:send") }
    if receive { expected.append("assistant:receive") }
    guard names == expected else { return nil }
  }
}
