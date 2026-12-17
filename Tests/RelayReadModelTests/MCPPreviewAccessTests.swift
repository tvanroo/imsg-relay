import Foundation
import Testing

@testable import RelayReadModel

@Suite("Independent preview access")
struct MCPPreviewAccessTests {
  private let a = MCPAssistantIdentity.local(token: UUID().uuidString)
  private let b = MCPAssistantIdentity.local(token: UUID().uuidString)
  private let remote = MCPCallerKind.remote(
    grantID: "cloud", approvedSources: [.photos, .immich], previewAllowed: true)
  private let images: Set<MCPSource> = [.photos, .immich]

  @Test func sharedUpgradeFreezesExistingPreviewsAcrossCloudChanges() throws {
    let legacy = """
      {"policyVersion":2,"local":["photos"],"remote":["photos"],
      "photoPreviewAllowed":true,"sourceVersions":{}}
      """
    var policy = try JSONDecoder().decode(MCPPolicySnapshot.self, from: Data(legacy.utf8))
    #expect(policy.isPhotoPreviewAllowed(for: .local))
    policy.setRemotePreviewAllowed(false)
    policy.local.formUnion(images)
    #expect(policy.localPreviewSources(for: nil) == [.photos])
    #expect(!policy.isPhotoPreviewAllowed(for: remote))
    policy.setRemotePreviewAllowed(true)
    #expect(policy.isPhotoPreviewAllowed(for: remote))
    #expect(!policy.isPhotoPreviewAllowed(for: .local, source: .immich))
    policy.localAssistants = ["A": a, "B": b]
    try policy.enableIndividualLocalAccess()
    #expect(policy.localPreviewSources(for: a) == [.photos])
    #expect(policy.localPreviewSources(for: b) == [.photos])
    #expect(policy.localPreviewSources(for: nil).isEmpty)
    #expect(policy.localPreviewSources(for: .local(token: "unregistered")).isEmpty)
    let data = try JSONEncoder().encode(policy)
    #expect(try JSONDecoder().decode(MCPPolicySnapshot.self, from: data) == policy)
    let raw = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(raw["photoPreviewAllowed"] as? Bool == false)
  }

  @Test func updatingCloudOnSharedMacDoesNotEnableOrRestoreLocalImages() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    let store = MCPPolicyStore(fileURL: file)
    try store.setLocalSources(images)
    try store.setRemoteSources(images)
    try store.setRemotePreviewAllowed(true)
    let cloudOnly = store.reload()
    #expect(cloudOnly.localPreviewSources(for: nil).isEmpty)
    #expect(cloudOnly.isPhotoPreviewAllowed(for: remote))
    try store.setPhotoPreviewAllowed(true)
    try store.setLocalEnabled(.photos, enabled: false)
    try store.setLocalEnabled(.photos, enabled: true)
    let narrowed = store.reload()
    #expect(narrowed.localPreviewSources(for: nil) == [.immich])
    #expect(!narrowed.isPhotoPreviewAllowed(for: .local))
    let cleared = try store.update { $0.disableSharedPreviews() }
    #expect(cleared.policyVersion > narrowed.policyVersion)
    #expect(cleared.local == narrowed.local)
    #expect(cleared.remote == narrowed.remote)
    #expect(cleared.isPhotoPreviewAllowed(for: remote, source: .immich))
    #expect(store.reload().localPreviewSources(for: nil).isEmpty)
    #expect(!cleared.usesIndividualLocalAccess)
  }

  @Test func previewsNarrowAndNeverReturnThroughBulkReads() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    let store = MCPPolicyStore(fileURL: file, individualAccessByDefault: true)
    try store.update {
      $0.localAssistants = ["A": a, "B": b]
      $0.local = images.union([.messages])
      $0.remote = images
      try $0.setLocalReadSources(images, for: a, previews: [.photos])
      try $0.setLocalReadSources(images, for: b, previews: [.immich])
    }
    let initial = store.reload()
    #expect(!initial.isPhotoPreviewAllowed(for: remote))
    try store.setRemotePreviewAllowed(true)
    let enabled = store.reload()
    #expect(enabled.localPreviewSources(for: a) == [.photos])
    #expect(enabled.localPreviewSources(for: b) == [.immich])
    #expect(enabled.isPhotoPreviewAllowed(for: remote))
    let noScope = MCPCallerKind.remote(
      grantID: "other", approvedSources: images, previewAllowed: false)
    #expect(!enabled.isPhotoPreviewAllowed(for: noScope))
    for disallowed in [MCPSource.messages, .immich] {
      #expect(throws: MCPErrorPayload.sourceDenied()) {
        try store.update {
          try $0.setLocalReadSources([.photos, .messages], for: a, previews: [disallowed])
        }
      }
    }
    #expect(store.reload() == enabled)
    try store.setLocalEnabled(.photos, enabled: false)
    try store.setLocalEnabled(.photos, enabled: true)
    try store.update { try $0.setLocalReadSources(images, for: a) }
    #expect(store.reload().localPreviewSources(for: a).isEmpty)
    #expect(store.snapshot().localPreviewSources(for: b) == [.immich])
    try store.update { try $0.setLocalReadSources([], for: b) }
    try store.update { try $0.setLocalReadSources(images, for: b) }
    #expect(store.reload().localPreviewSources(for: b).isEmpty)
  }

  @Test func oldIndividualGrantsMigrateOnlyApprovedSourcesAndRejectBadInput() throws {
    var policy = MCPPolicySnapshot(local: images)
    policy.localAssistants = ["A": a]
    try policy.enableIndividualLocalAccess()
    try policy.setLocalReadSources([.photos], for: a)
    let data = try JSONEncoder().encode(policy)
    var root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    var section = try #require(root["scopedAccess"] as? [String: Any])
    var grants = try #require(section["individualReads"] as? [[String: Any]])
    func decode(_ root: [String: Any]) throws -> MCPPolicySnapshot {
      try JSONDecoder().decode(
        MCPPolicySnapshot.self, from: JSONSerialization.data(withJSONObject: root))
    }
    for invalid in [["photos", "photos"], ["messages"], ["immich"]] {
      grants[0]["previews"] = invalid
      section["individualReads"] = grants
      root["scopedAccess"] = section
      #expect(throws: (any Error).self) { try decode(root) }
    }
    grants[0]["previews"] = nil
    section["individualReads"] = grants
    root["scopedAccess"] = section
    #expect(throws: (any Error).self) { try decode(root) }
    root["photoPreviewAllowed"] = true
    root["previewAccess"] = nil
    let migrated = try decode(root)
    #expect(migrated.localPreviewSources(for: a) == [.photos])
    #expect(try decode(root) == migrated)
  }
}
