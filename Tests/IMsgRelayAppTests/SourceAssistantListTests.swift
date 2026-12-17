import Foundation
import RelayMCP
import RelayReadModel
import Testing

@testable import IMsgRelayApp

@MainActor
struct SourceAssistantListTests {
  private let now = Date(timeIntervalSince1970: 1_800_000_000)

  private func grant(
    _ id: Int, approved: Set<MCPSource> = [.messages], pending: Bool = false,
    device: String = "mac", expired: Bool = false, revoked: Bool = false,
    previews: Bool = false, revision: Int = 1, content: Set<MCPSource> = []
  ) -> CloudAuthorizedGrant {
    CloudAuthorizedGrant(
      grantId: String(format: "fixture-%08d", id), clientId: "fixture", clientName: "Assistant",
      deviceId: device, sources: approved, allowsPhotoPreview: previews,
      expiresAt: now.addingTimeInterval(expired ? 0 : 300), isRevoked: revoked,
      grantRevision: revision, catalogRevision: 2, contentSources: content,
      requestedSources: pending ? [.messages, .mail] : approved.union([.messages]),
      requestedContentSources: content,
      pendingApproval: pending)
  }

  private func local(
    _ harness: HarnessID, _ identity: MCPAssistantIdentity? = nil, installed: Bool = true
  ) -> HarnessDetectionResult {
    HarnessDetectionResult(
      harness: harness, status: installed ? .configured : .availableNotConfigured,
      targetPath: URL(fileURLWithPath: "/fixture"), cliAvailable: false, appInstalled: true,
      assistantIdentity: identity)
  }

  @Test func oneHundredSameNamedAssistantsKeepTheirExactTargets() {
    let grants = (1...100).map { grant($0, approved: $0.isMultiple(of: 2) ? [.messages] : []) }
    let rows = SourceAssistantRow.rows(
      for: .messages, policy: MCPPolicySnapshot(local: [.messages], remote: [.messages]),
      detections: [], grants: grants, deviceID: "mac", now: now)
    #expect(rows.count == 100)
    #expect(Set(rows.map(\.id)).count == 100)
    #expect(SourceAssistantFilter(status: .allowed).matches(rows).count == 50)
    #expect(SourceAssistantFilter(status: .off).matches(rows).count == 50)
    for grant in grants {
      let suffix = String(grant.grantId.suffix(8))
      #expect(grant.grantId.count > suffix.count)
      let filter = SourceAssistantFilter(query: "  " + suffix + "  ")
      let result = filter.matches(rows)
      #expect(result.count == 1)
      guard case .cloud(let target) = result.first?.connection else {
        Issue.record("Missing connection")
        return
      }
      #expect(target == grant)
    }
    let filter = SourceAssistantFilter(query: "  cLoUd  ", status: .off)
    #expect(filter.matches(rows).count == 50)
    #expect(SourceAssistantFilter(query: grants[0].grantId).matches(rows).isEmpty)
    let unmatched = SourceAssistantFilter(
      query: String(grants[0].grantId.suffix(8)), status: .allowed)
    #expect(unmatched.active && unmatched.matches(rows).isEmpty)
    #expect(SourceAssistantFilter().matches(rows).count == 100)
  }

  @Test func pendingAndMissingSelectionsAreSpecificToTheCurrentSource() {
    let grants = [
      grant(1, pending: true), grant(2, approved: [.mail]), grant(3), grant(4, expired: true),
      grant(5, revoked: true), grant(6, device: "other"),
    ]
    func list(_ source: MCPSource, _ policy: MCPPolicySnapshot) -> [SourceAssistantRow] {
      SourceAssistantRow.rows(
        for: source, policy: policy, detections: [], grants: grants, deviceID: "mac", now: now)
    }
    let policy = MCPPolicySnapshot(local: [.mail, .messages], remote: [.mail, .messages])
    let mail = list(.mail, policy)
    #expect(mail.map(\.status) == [.review, .review, .off])
    #expect(mail.map(\.detail) == ["Cloud · Pending", "Cloud · Review selection", "Cloud · Off"])
    #expect(SourceAssistantFilter(status: .review).matches(mail).count == 2)
    #expect(list(.messages, policy).map(\.status) == [.allowed, .off, .allowed])
    #expect(list(.mail, .empty).map(\.status) == [.review, .off, .off])
    #expect(list(.contacts, policy).isEmpty)
  }

  @Test func localChoicesFollowIdentityContentLimitAndSharedMode() throws {
    let identity = MCPAssistantIdentity.local(token: UUID().uuidString)
    let other = MCPAssistantIdentity.local(token: UUID().uuidString)
    let detections = [
      local(.codexCLI, identity), local(.cursor, other), local(.claudeDesktop),
      local(.antigravity, installed: false),
    ]
    var policy = MCPPolicySnapshot(local: [.messages, .mail], localContentSources: [.mail])
    policy.localAssistants[HarnessID.codexCLI.rawValue] = identity
    policy.localAssistants[HarnessID.cursor.rawValue] = other
    try policy.setLocalSelections(
      [.mail: MCPResourceSelection(resourceIDs: ["A", "B"], canReadContent: true)], for: identity)
    try policy.setLocalSelections([.mail: MCPResourceSelection(resourceIDs: ["C"])], for: other)
    func list(_ source: MCPSource) -> [SourceAssistantRow] {
      SourceAssistantRow.rows(
        for: source, policy: policy, detections: detections, grants: [], deviceID: nil, now: now)
    }
    #expect(list(.messages).count == 3)
    #expect(list(.messages).allSatisfy { $0.detail == "Local · Read only · Shared" })
    let mail = list(.mail)
    #expect(
      mail.map(\.detail) == [
        "Local · Full content · 2 selected", "Local · Search only · 1 selected", "Local · Off",
      ])
    #expect(SourceAssistantFilter(query: "SEARCH ONLY").matches(mail).first?.id == "local/cursor")
    try policy.enableIndividualLocalAccess()
    #expect(list(.messages).map(\.status) == [.allowed, .allowed, .off])
    #expect(!list(.messages).contains { $0.detail.contains("Shared") })
    policy.localContentSources = []
    #expect(list(.mail).first?.detail == "Local · Search only · 2 selected")
    policy.localAssistants[HarnessID.codexCLI.rawValue] = other
    #expect(list(.mail).first?.status == .off)
    #expect(list(.messages).first?.status == .off)
  }

  @Test func imageAccessReflectsPerLibraryAndCloudPreviewLimits() throws {
    let identity = MCPAssistantIdentity.local(token: UUID().uuidString)
    let images: Set<MCPSource> = [.photos, .immich]
    var policy = MCPPolicySnapshot(local: images, remote: images)
    policy.localAssistants[HarnessID.codexCLI.rawValue] = identity
    try policy.enableIndividualLocalAccess()
    try policy.setLocalReadSources(images, for: identity, previews: [.photos])
    policy.setRemotePreviewAllowed(true)
    let grants = [grant(1, approved: images, previews: true), grant(2, approved: images)]
    func details(_ source: MCPSource) -> [String] {
      SourceAssistantRow.rows(
        for: source, policy: policy, detections: [local(.codexCLI, identity)],
        grants: grants, deviceID: "mac", now: now
      ).map(\.detail)
    }
    #expect(
      details(.photos) == [
        "Local · Read only · Includes previews",
        "Cloud · Read only · Includes previews",
        "Cloud · Read only · Metadata only",
      ])
    #expect(
      details(.immich) == [
        "Local · Read only · Metadata only",
        "Cloud · Read only · Includes previews",
        "Cloud · Read only · Metadata only",
      ])
    policy.setRemotePreviewAllowed(false)
    #expect(
      details(.photos) == [
        "Local · Read only · Includes previews",
        "Cloud · Read only · Metadata only",
        "Cloud · Read only · Metadata only",
      ])
    try policy.setLocalReadSources([], for: identity, previews: [])
    policy.remote = []
    for source in images {
      #expect(
        details(source) == [
          "Local · Off", "Cloud · Off in Cloud Bridge", "Cloud · Off in Cloud Bridge",
        ])
    }
  }

  @Test func cloudResourceAccessRequiresTheCurrentGrantRevision() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = MCPPolicyStore(fileURL: root.appendingPathComponent("policy.json"))
    try store.update {
      $0.local = [.mail]
      $0.remote = [.mail]
      $0.localContentSources = [.mail]
      $0.remoteContentSources = [.mail]
    }
    let current = grant(1, approved: [.mail], revision: 3, content: [.mail])
    let selection = MCPResourceSelection(resourceIDs: ["first", "second"], canReadContent: true)
    let policy = try store.setSelections(
      [.mail: selection], for: current.identity, grantRevision: 3)
    func rows(_ grant: CloudAuthorizedGrant) -> [SourceAssistantRow] {
      SourceAssistantRow.rows(
        for: .mail, policy: policy, detections: [], grants: [grant], deviceID: "mac", now: now)
    }
    #expect(rows(current).first?.status == .allowed)
    #expect(rows(current).first?.detail == "Cloud · Full content · 2 selected")
    let limited = grant(1, approved: [.mail], revision: 3)
    #expect(rows(limited).first?.detail == "Cloud · Search only · 2 selected")
    let changed = grant(1, approved: [.mail], revision: 4, content: [.mail])
    #expect(rows(changed).first?.status == .review)
    #expect(rows(changed).first?.detail == "Cloud · Review selection")
    #expect(SourceAssistantFilter(status: .allowed).matches(rows(changed)).isEmpty)
  }
}
