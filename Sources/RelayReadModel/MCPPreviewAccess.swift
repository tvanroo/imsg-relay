/// The original flag applied to cloud and local clients. New saves keep the cloud
/// limit separate from shared local approvals and each individual read grant.
struct MCPPreviewAccess: Codable {
  let remote: Bool
  let shared: [MCPSource]

  init(_ snapshot: MCPPolicySnapshot) {
    remote = snapshot.photoPreviewAllowed
    shared = MCPSource.allCases.filter(snapshot.sharedLocalPreviews.contains)
  }
}

extension MCPPolicySnapshot {
  static let imageSources: Set<MCPSource> = [.photos, .immich]

  mutating func applyPreviewAccess(_ access: MCPPreviewAccess) throws {
    guard !photoPreviewAllowed, Set(access.shared).count == access.shared.count else {
      throw MCPErrorPayload.sourceDenied()
    }
    photoPreviewAllowed = access.remote
    sharedLocalPreviews = Set(access.shared)
  }

  /// A shared installation can revoke inherited images without disconnecting
  /// unidentified clients or changing any remote grant.
  public mutating func disableSharedPreviews() {
    sharedLocalPreviews.removeAll()
  }

  public mutating func setRemotePreviewAllowed(_ allowed: Bool) {
    photoPreviewAllowed = allowed
  }
}

extension MCPPolicyStore {
  @discardableResult
  public func setRemotePreviewAllowed(_ allowed: Bool) throws -> MCPPolicySnapshot {
    try update { $0.setRemotePreviewAllowed(allowed) }
  }
}
