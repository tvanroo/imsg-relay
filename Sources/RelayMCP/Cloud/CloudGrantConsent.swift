import Foundation
import RelayReadModel

/// Only coarse source sets cross the device boundary. Resource selections stay on the Mac.
enum CloudGrantConsent {
  static func validate(
    grantRevision: Int, catalogRevision: Int, sources: Set<MCPSource>,
    contentSources: Set<MCPSource>
  ) throws {
    guard grantRevision > 0, grantRevision <= MCPToolCatalog.maxIntegerValue,
      let catalog = MCPCatalogRevision(rawValue: catalogRevision),
      sources.isSubset(of: catalog.sources),
      contentSources.isSubset(of: sources),
      contentSources.allSatisfy(\.isExpanded)
    else { throw CloudBridgeError.invalidPolicy("Invalid assistant access or revision.") }
  }

  static func validate(policy: MCPPolicySnapshot) throws {
    guard policy.remote.isSubset(of: policy.local) else {
      throw CloudBridgeError.invalidPolicy("remote sources must be a subset of local sources.")
    }
    guard policy.localContentSources.isSubset(of: policy.local),
      policy.localContentSources.allSatisfy(\.isExpanded),
      policy.remoteContentSources.isSubset(of: policy.remote),
      policy.remoteContentSources.isSubset(of: policy.localContentSources),
      !policy.photoPreviewAllowed || policy.local.contains(.photos)
        || policy.local.contains(.immich)
    else { throw CloudBridgeError.invalidPolicy("Invalid content or preview permissions.") }
  }

  static func decodeGrants(from payload: MCPJSONValue) throws -> [CloudAuthorizedGrant] {
    guard let field = payload["grants"] else { return [] }
    guard let records = field.arrayValue else { throw invalidGrant }
    var seen = Set<String>()
    return try records.map { record in
      let grant = try decodeGrant(record)
      guard seen.insert(grant.grantId).inserted else { throw invalidGrant }
      return grant
    }
  }

  private static let invalidGrant = LiveCloudClientError.invalidResponse(
    "Invalid assistant permissions.")

  static func decodeGrant(_ record: MCPJSONValue) throws -> CloudAuthorizedGrant {
    guard let id = record["grantId"]?.stringValue, LiveCloudBridgeClient.isLowercaseUUID(id),
      let device = record["deviceId"]?.stringValue, LiveCloudBridgeClient.isLowercaseUUID(device),
      let clientID = record["clientId"]?.stringValue,
      LiveCloudBridgeClient.isLowercaseUUID(clientID),
      let name = record["clientName"]?.stringValue,
      record["scope"]?.stringValue != nil,
      let scope = CloudAssistantScope(record["scope"]), !scope.messaging,
      record["status"] == nil || record["status"] == .string("active")
        || record["status"] == .string("revoked"),
      let expiry = record["expires"]?.epochDate,
      record["revoked"] == nil || record["revoked"] == .null || record["revoked"]?.epochDate != nil
    else { throw invalidGrant }

    let sources = try sourceSet(record["sources"])
    // Legacy endpoints omit the entire consent block. Partial metadata must not look like a
    // fresh grant with revision one, or permit new sources without an explicit approval.
    let legacy = [
      "grantRevision", "catalogRevision", "requestedSources", "requestedContentSources",
      "contentSources", "pendingApproval",
    ].allSatisfy { record[$0] == nil }
    let revision: Int
    let catalog: Int
    let requested: Set<MCPSource>
    let requestedContent: Set<MCPSource>
    let content: Set<MCPSource>
    let pending: Bool
    if legacy {
      revision = 1
      catalog = MCPCatalogRevision.legacy.rawValue
      requested = sources
      requestedContent = []
      content = []
      pending = false
    } else {
      guard record["status"] != nil, let grantRevision = record["grantRevision"]?.intValue,
        let catalogRevision = record["catalogRevision"]?.intValue,
        let pendingApproval = record["pendingApproval"]?.boolValue
      else { throw invalidGrant }
      revision = Int(grantRevision)
      catalog = Int(catalogRevision)
      pending = pendingApproval
      requested = try sourceSet(record["requestedSources"])
      requestedContent = try sourceSet(record["requestedContentSources"])
      content = try sourceSet(record["contentSources"])
      guard sources.isSubset(of: requested), content.isSubset(of: requestedContent),
        requestedContent.isSubset(of: requested), requestedContent.allSatisfy(\.isExpanded),
        !pending || !sources.contains(where: \.isExpanded)
      else { throw invalidGrant }
    }
    // The grant view keeps the original read-only scope for older Macs. Only
    // authenticated calls carry the composite scope. Do not merge both forms.
    let send = record["assistantSend"] == .bool(true)
    let receive = record["assistantReceive"] == .bool(true)
    guard record["assistantSend"] == nil || send, record["assistantReceive"] == nil || receive,
      !(send || receive) || catalog == MCPCatalogRevision.expanded.rawValue
    else { throw invalidGrant }
    try validate(
      grantRevision: revision, catalogRevision: catalog, sources: sources, contentSources: content)
    return CloudAuthorizedGrant(
      grantId: id, clientId: clientID, clientName: name,
      pairCodeMask: record["pairCodeMask"]?.stringValue, deviceId: device, sources: sources,
      allowsPhotoPreview: scope.preview,
      createdAt: record["created"]?.epochDate, expiresAt: expiry,
      revokedAt: record["revoked"]?.epochDate,
      isRevoked: record["status"] == .string("revoked") || record["revoked"]?.epochDate != nil,
      grantRevision: revision, catalogRevision: catalog, contentSources: content,
      requestedSources: requested, requestedContentSources: requestedContent,
      pendingApproval: pending, allowsAssistantSend: send, allowsAssistantReceive: receive)
  }

  static func sourceSet(_ field: MCPJSONValue?) throws -> Set<MCPSource> {
    guard let names = field?.arrayValue, names.count <= MCPSource.allCases.count else {
      throw invalidGrant
    }
    var result = Set<MCPSource>()
    for value in names {
      guard let name = value.stringValue, let source = MCPSource(rawValue: name),
        result.insert(source).inserted
      else { throw invalidGrant }
    }
    return result
  }
}

extension CloudAuthorizedGrant {
  /// Lowered ceilings trim existing approvals. Raising them later must not restore permission.
  func narrowed(to policy: CloudDevicePolicy) -> Self {
    let reduced = sources.intersection(policy.remote)
    let content = contentSources.intersection(policy.remoteContentSources)
    let catalog = min(policy.catalogRevision, catalogRevision)
    let preview =
      allowsPhotoPreview && policy.photoPreviewAllowed
      && (reduced.contains(.photos) || reduced.contains(.immich))
    let send = allowsAssistantSend && policy.supportsAssistantMessaging
    let receive = allowsAssistantReceive && policy.supportsAssistantMessaging
    guard
      allowsAssistantSend != send || allowsAssistantReceive != receive
        || sources != reduced || contentSources != content || catalogRevision != catalog
        || allowsPhotoPreview != preview
    else { return self }
    return Self(
      grantId: grantId, clientId: clientId, clientName: clientName, pairCodeMask: pairCodeMask,
      deviceId: deviceId, sources: reduced, allowsPhotoPreview: preview,
      createdAt: createdAt, expiresAt: expiresAt, revokedAt: revokedAt, isRevoked: isRevoked,
      grantRevision: grantRevision + 1, catalogRevision: catalog, contentSources: content,
      requestedSources: requestedSources, requestedContentSources: requestedContentSources,
      pendingApproval: pendingApproval, allowsAssistantSend: send, allowsAssistantReceive: receive)
  }
}

/// A device policy cannot carry Mac-only labels, selections, or per-resource revisions.
struct CloudDevicePolicy: Equatable {
  let version: Int
  let local: Set<MCPSource>
  let remote: Set<MCPSource>
  let remoteContentSources: Set<MCPSource>
  let photoPreviewAllowed: Bool
  let gmail: Bool
  let catalogRevision: Int
  let supportsAssistantMessaging: Bool

  init(_ policy: MCPPolicySnapshot, supportsAssistantMessaging: Bool = false) throws {
    try CloudGrantConsent.validate(policy: policy)
    self.supportsAssistantMessaging = supportsAssistantMessaging
    version = policy.policyVersion
    local = policy.local
    remote = policy.remote
    remoteContentSources = policy.remoteContentSources
    photoPreviewAllowed = policy.photoPreviewAllowed
    gmail = policy.gmailFallbackActive
    catalogRevision =
      supportsAssistantMessaging || local.contains(where: \.isExpanded)
      ? MCPCatalogRevision.expanded.rawValue : MCPCatalogRevision.legacy.rawValue
  }

  func changesAccess(from previous: Self?) -> Bool {
    remote != previous?.remote || remoteContentSources != previous?.remoteContentSources
      || photoPreviewAllowed != previous?.photoPreviewAllowed
      || (previous?.supportsAssistantMessaging == true && !supportsAssistantMessaging)
  }

  var requestBody: [String: Any] {
    var body: [String: Any] = [
      "policyVersion": version, "local": local.map(\.rawValue).sorted(),
      "remote": remote.map(\.rawValue).sorted(), "preview": photoPreviewAllowed,
      "gmail": gmail,
    ]
    if catalogRevision == MCPCatalogRevision.expanded.rawValue {
      body["catalogRevision"] = catalogRevision
      body["remoteContentSources"] = remoteContentSources.map(\.rawValue).sorted()
    }
    if supportsAssistantMessaging { body["assistantMessaging"] = true }
    return body
  }
}
