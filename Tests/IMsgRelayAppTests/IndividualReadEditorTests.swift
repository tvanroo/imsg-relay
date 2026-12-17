import Foundation
import RelayMCP
import RelayReadModel
import Testing

@testable import IMsgRelayApp

@MainActor
struct IndividualReadEditorTests {
  private func fixture(_ root: URL) throws -> RelayMCPViewModel {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let store = MCPPolicyStore(fileURL: root.appendingPathComponent("policy.json"))
    try store.setLocalSources([.messages, .contacts, .mail])
    return RelayMCPViewModel(
      policyStore: store,
      harnessService: HarnessInstallerService(
        environment: HarnessEnvironment(
          homeDirectory: root, applicationsDirectory: root.appendingPathComponent("Applications"),
          cliSearchPaths: [])),
      receiptStore: HarnessReceiptStore(fileURL: root.appendingPathComponent("receipts.json")),
      identityStore: DeviceIdentityStore(stateFileURL: root.appendingPathComponent("cloud.json")),
      cloudClient: MockCloudBridgeClient())
  }

  @Test(arguments: [HarnessID.claudeDesktop, HarnessID.codexCLI])
  func saveOriginalSourcesOnly(_ harness: HarnessID) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = try fixture(root)
    await model.installHarness(harness)
    let initial = model.policy
    let identity = try #require(model.beginLocalAccess(for: harness))
    var draft = AssistantDraft(local: identity, policy: initial)
    #expect(!draft.individualLocalAccess)
    #expect(draft.legacy == [.contacts, .messages])
    draft.legacy.remove(.contacts)
    let saved = await model.saveLocalAccess(
      draft, harness: harness, identity: identity, original: initial)
    try #require(saved)
    #expect(model.policyStore.reload().usesIndividualLocalAccess)
    #expect(model.policy.localReadSources(for: nil).isEmpty)
    #expect(model.effectiveLocalSources(for: harness) == [.messages])
    var updated = AssistantDraft(local: identity, policy: model.policy)
    #expect(updated.individualLocalAccess)
    updated.setAll(true, grant: nil, policy: model.policy)
    #expect(updated.legacy == [.messages, .contacts])
    #expect(updated.level(.mail) == .search)
    updated.setAll(false, grant: nil, policy: model.policy)
    #expect(updated.enabled.isEmpty)
    let cleared = await model.saveLocalAccess(
      updated, harness: harness, identity: identity, original: model.policy)
    try #require(cleared)
    #expect(model.effectiveLocalSources(for: harness).isEmpty)
    #expect(model.policy.local == initial.local)
    #expect(model.policy.remote == initial.remote)
  }

  @Test func newAndReconnectedAssistantsStartOff() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = try fixture(root)
    let harness = HarnessID.claudeDesktop
    await model.installHarness(harness)
    let identity = try #require(model.beginLocalAccess(for: harness))
    var draft = AssistantDraft(local: identity, policy: model.policy)
    draft.individualLocalAccess = true
    draft.selections[.mail] = MCPResourceSelection(resourceIDs: ["fixture"])
    let saved = await model.saveLocalAccess(
      draft, harness: harness, identity: identity, original: model.policy)
    try #require(saved)
    await model.previewInstall(for: .codexCLI)
    try #require(model.previewAssistantToken != nil)
    await model.installHarness(.codexCLI)
    try #require(model.localIdentity(for: .codexCLI) != nil)
    #expect(model.effectiveLocalSources(for: .codexCLI).isEmpty)
    #expect(model.effectiveLocalSources(for: harness) == [.contacts, .messages, .mail])
    model.revokeLocalAccess(harness)
    #expect(model.effectiveLocalSources(for: harness).isEmpty)
    #expect(model.policyStore.reload().selections(for: identity).isEmpty)
    let newID = try #require(model.beginLocalAccess(for: harness))
    #expect(identity != newID)
    var newDraft = AssistantDraft(local: newID, policy: model.policy)
    #expect(newDraft.enabled.isEmpty)
    newDraft.legacy = [.contacts]
    let reconnected = await model.saveLocalAccess(
      newDraft, harness: harness, identity: newID, original: model.policy)
    try #require(reconnected)
    #expect(model.effectiveLocalSources(for: harness) == [.contacts])
    #expect(model.policy.localReadSources(for: identity).isEmpty)
  }

  @Test func failedSelectionCannotChangeOtherPermissions() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = try fixture(root)
    let identity = MCPAssistantIdentity.local(token: UUID().uuidString)
    let initial = model.policy
    var draft = AssistantDraft(local: identity, policy: initial)
    draft.individualLocalAccess = true
    draft.legacy = [.contacts]
    draft.selections[.mail] = MCPResourceSelection(resourceIDs: ["*"])
    #expect(throws: MCPErrorPayload.sourceDenied()) {
      try model.policyStore.update {
        try draft.applyLocal(to: &$0, harness: .codexCLI, identity: identity, registering: true)
      }
    }
    #expect(model.policyStore.reload() == initial)
  }
}
