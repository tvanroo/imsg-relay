import Foundation
import RelayCore
import RelayMCP
import RelayReadModel
import Testing

@testable import IMsgRelayApp

@MainActor struct SourceAssistantBulkTests {
  private func fixture(
    _ root: URL, local: Set<MCPSource> = [.safari, .mail, .messages, .photos]
  ) throws -> RelayMCPViewModel {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let store = MCPPolicyStore(fileURL: root.appendingPathComponent("policy.json"))
    try store.update {
      $0.local = local
      $0.remote = local
      $0.localContentSources = [.safari]
    }
    return RelayMCPViewModel(
      policyStore: store,
      harnessService: HarnessInstallerService(
        environment: HarnessEnvironment(
          homeDirectory: root, applicationsDirectory: root.appendingPathComponent("Applications"),
          cliSearchPaths: [])),
      receiptStore: HarnessReceiptStore(fileURL: root.appendingPathComponent("receipts.json")),
      identityStore: DeviceIdentityStore(stateFileURL: root.appendingPathComponent("cloud.json")),
      cloudClient: MockCloudBridgeClient(), tccChecker: StaticTCCAuthorizationChecker())
  }

  private func rows(
    _ model: RelayMCPViewModel, source: MCPSource = .safari
  ) -> [SourceAssistantRow] {
    SourceAssistantRow.rows(
      for: source, policy: model.policy, detections: model.harnessDetections, grants: model.grants,
      deviceID: model.cloudState.deviceId, now: Date())
  }

  private func grant(
    _ id: String = "cloud", pending: Bool = false, previews: Bool = false
  ) -> CloudAuthorizedGrant {
    CloudAuthorizedGrant(
      grantId: id, clientId: "client", clientName: "Assistant",
      deviceId: "mac", sources: [.messages], allowsPhotoPreview: previews,
      expiresAt: Date().addingTimeInterval(300), isRevoked: false, grantRevision: 2,
      catalogRevision: 2, requestedSources: [.safari, .photos, .messages], pendingApproval: pending)
  }

  @Test func selectsOnceAndKeepsExistingScopeAndRouteLimits() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = try fixture(root)
    let identity = MCPAssistantIdentity.local(token: UUID().uuidString)
    let old = MCPResourceSelection(resourceIDs: ["existing"], fields: ["tabs"])
    model.policy = try model.policyStore.update {
      $0.localAssistants[HarnessID.codexCLI.rawValue] = identity
      try $0.setLocalSelections(
        [.safari: old, .mail: .init(resourceIDs: ["inbox"])], for: identity)
    }
    model.harnessDetections = [
      HarnessDetectionResult(
        harness: .codexCLI, status: .configured, targetPath: root, cliAvailable: false,
        appInstalled: true, assistantIdentity: identity)
    ]
    model.cloudState.deviceId = "mac"
    let cloud = grant()
    model.grants = [cloud, grant("pending", pending: true)]
    let plan = SourceAssistantBulk(source: .safari, rows: rows(model), model: model)
    #expect(plan.entries.count == 3)
    #expect(plan.changes.count == 2)
    #expect(plan.needsItems.map(\.id) == ["cloud/cloud"])
    var items = plan.itemsDraft
    #expect(!plan.canApply(items))
    items.selections[.safari] = .init(resourceIDs: ["new"], fields: ["bookmarks"])
    #expect(plan.canApply(items))
    let local = try #require(plan.draft(for: plan.changes[0], items: items))
    #expect(local.selections[.safari]?.resourceIDs == old.resourceIDs)
    #expect(local.selections[.safari]?.fields == old.fields)
    #expect(local.level(.safari) == .full)
    #expect(local.selections[.mail]?.resourceIDs == ["inbox"])
    var remote = try #require(plan.draft(for: plan.changes[1], items: items))
    #expect(remote.selections[.safari]?.resourceIDs == ["new"])
    #expect(remote.level(.safari) == .search)
    #expect(remote.legacy == [.messages])
    #expect(remote.onlyAddsReadAccess(to: .safari, grant: cloud, policy: model.policy))
    remote.legacy.remove(.messages)
    #expect(!remote.onlyAddsReadAccess(to: .safari, grant: cloud, policy: model.policy))
    model.grants = [grant(previews: true)]
    let photo = SourceAssistantBulk(
      source: .photos, rows: rows(model, source: .photos), model: model)
    #expect(photo.changes.isEmpty)
  }

  @Test func filteredOlderLaunchersNeedReviewAndAreBoundIndividually() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = try fixture(root)
    for harness in [HarnessID.codexCLI, HarnessID.claudeDesktop] {
      let result = try await model.harnessService.install(for: harness)
      try model.receiptStore.save(#require(result.receipt))
    }
    await model.refreshHarnesses()
    let visible = SourceAssistantFilter(query: "Codex").matches(rows(model))
    let plan = SourceAssistantBulk(source: .safari, rows: visible, model: model)
    #expect(plan.changes.count == 1)
    #expect(plan.changes.first?.setup != nil)
    #expect(model.localIdentity(for: .codexCLI) == nil)
    var items = plan.itemsDraft
    items.selections[.safari] = .init(resourceIDs: ["new"], fields: ["bookmarks"])
    let saved = await model.applySourceBulk(plan, items: items)
    #expect(saved == 1)
    #expect(model.localIdentity(for: .codexCLI) != nil)
    #expect(model.localIdentity(for: .claudeDesktop) == nil)
    #expect(model.effectiveLocalSources(for: .codexCLI).contains(.safari))
    #expect(!model.effectiveLocalSources(for: .claudeDesktop).contains(.safari))
    #expect(!model.policy.usesIndividualLocalAccess)
    #expect(model.policy.local == plan.original.local)
    #expect(model.policy.remote == plan.original.remote)
    #expect(await model.applySourceBulk(plan, items: items) == 0)
  }

  @Test func staleSecondLauncherStopsAfterFirstSaveWithoutReplacingChangedConfiguration()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = try fixture(root)
    for harness in [HarnessID.codexCLI, HarnessID.claudeDesktop] {
      let result = try await model.harnessService.install(for: harness)
      try model.receiptStore.save(#require(result.receipt))
    }
    await model.refreshHarnesses()
    let plan = SourceAssistantBulk(source: .safari, rows: rows(model), model: model)
    try #require(plan.changes.count == 2)
    let first = try #require(plan.changes[0].setup)
    let second = try #require(plan.changes[1].setup)
    let path = second.previous.targetPath
    try #require(path.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path + "/"))
    let changed = try Data(contentsOf: path) + Data("\n".utf8)
    try changed.write(to: path)
    var items = plan.itemsDraft
    items.selections[.safari] = .init(resourceIDs: ["new"], fields: ["bookmarks"])
    let saved = await model.applySourceBulk(plan, items: items)
    #expect(saved == 1)
    #expect(model.localIdentity(for: first.harness) == first.identity)
    #expect(model.localIdentity(for: second.harness) == nil)
    #expect(model.localAccessDraft == nil)
    #expect(try Data(contentsOf: path) == changed)
  }

  @Test func offLimitsAndUnavailableReadersCannotBeRaised() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = try fixture(root, local: [.messages])
    model.cloudState.deviceId = "mac"
    model.grants = [grant()]
    let listed = rows(model)
    #expect(listed.count == 1)
    for source in [MCPSource.safari, .whatsapp] {
      let plan = SourceAssistantBulk(source: source, rows: listed, model: model)
      #expect(plan.changes.isEmpty)
      #expect(!plan.canApply(plan.itemsDraft))
    }
  }

  @Test func cloudUpdatePreservesOtherReadsDuringFailedRetry() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let key = SyntheticDeviceKey()
    let device = UUID().uuidString.lowercased()
    let identity = DeviceIdentityStore(
      stateFileURL: root.appendingPathComponent("cloud.json"), backend: key)
    try identity.updateSnapshot {
      $0.deviceId = device
      $0.selectedSlot = 1
      $0.entitlementState = .active
    }
    let policy = MCPPolicyStore(fileURL: root.appendingPathComponent("permissions.json"))
    let initial = try policy.update {
      $0.local = [.messages]
      $0.remote = [.messages]
    }
    let client = MockCloudBridgeClient()
    try await client.seedOccupiedSlot(slot: 1, deviceId: device, publicKey: key.key.publicKey)
    _ = try await client.syncRemotePolicy(deviceId: device, policy: initial)
    let pairing = try await client.issuePairingCode(deviceId: device)
    try await client.confirmPairing(deviceId: device, requestId: pairing.requestId, approved: true)
    let model = RelayMCPViewModel(
      policyStore: policy,
      receiptStore: HarnessReceiptStore(fileURL: root.appendingPathComponent("receipts.json")),
      identityStore: identity, cloudClient: client, tccChecker: StaticTCCAuthorizationChecker())
    model.entitlementVerifier = EntitlementVerifier(
      pinnedKeysByKID: ["mock-k1": client.issuerPublicKey],
      expectedIssuer: "https://api.mac-relay.com")
    await model.refreshCloudStatus()
    let original = try #require(model.grants.first)
    var draft = AssistantDraft(grant: original, policy: initial)
    draft.set(.search, for: .mail)
    draft.selections[.mail]?.resourceIDs = ["inbox"]
    guard case .saved = await model.saveRemote(draft, grant: original, original: initial) else {
      Issue.record("Fixture could not establish an existing selection.")
      return
    }
    model.policy = try policy.update {
      $0.local.insert(.safari)
      $0.remote.insert(.safari)
      $0.localContentSources.insert(.safari)
    }
    #expect(await model.syncRemotePolicyIfBound())
    let before = try #require(model.grants.first)
    let plan = SourceAssistantBulk(source: .safari, rows: rows(model), model: model)
    #expect(plan.changes.count == 1)
    var items = plan.itemsDraft
    items.selections[.safari] = .init(resourceIDs: ["bookmarks"], fields: ["bookmarks"])
    await client.setEntitlementState(.paused)
    #expect(await model.applySourceBulk(plan, items: items) == 0)
    #expect(policy.reload() == plan.original)
    #expect(model.effectiveCloudSources(for: before) == [.messages, .mail])
    await client.setEntitlementState(.active)
    #expect(await model.applySourceBulk(plan, items: items) == 1)
    let result = try #require(model.grants.first)
    #expect(result.grantRevision == before.grantRevision + 1)
    #expect(model.effectiveCloudSources(for: result) == [.messages, .mail, .safari])
    #expect(
      policy.reload().effectiveSelection(for: result.caller, source: .mail)?.resourceIDs == [
        "inbox"
      ])
    #expect(
      policy.reload().effectiveSelection(for: result.caller, source: .safari)?.canReadContent
        == false)
    #expect(!result.allowsAssistantSend && !result.allowsPhotoPreview)
  }
}
