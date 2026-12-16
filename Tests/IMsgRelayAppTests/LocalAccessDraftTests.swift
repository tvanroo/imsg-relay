import Foundation
import RelayMCP
import RelayReadModel
import Testing

@testable import IMsgRelayApp

@MainActor
struct LocalAccessDraftTests {
  @Test(arguments: [HarnessID.claudeDesktop, HarnessID.codexCLI])
  func upgradeInPlace(_ harness: HarnessID) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let service = HarnessInstallerService(
      environment: HarnessEnvironment(
        homeDirectory: root, applicationsDirectory: root.appendingPathComponent("Applications"),
        cliSearchPaths: []))
    let store = MCPPolicyStore(fileURL: root.appendingPathComponent("policy.json"))
    let receipts = HarnessReceiptStore(fileURL: root.appendingPathComponent("receipts.json"))
    let result = try await service.install(for: harness)
    try receipts.save(#require(result.receipt))
    let original = try store.setLocalSources([.messages, .callHistory])
    let model = RelayMCPViewModel(
      policyStore: store, harnessService: service,
      receiptStore: receipts,
      identityStore: DeviceIdentityStore(stateFileURL: root.appendingPathComponent("cloud.json")),
      cloudClient: MockCloudBridgeClient())
    await model.refreshHarnesses()
    let identity = try #require(model.beginLocalAccess(for: harness))
    var draft = AssistantDraft(local: identity, policy: original)
    #expect(draft.enabled == [.messages])
    #expect(model.localIdentity(for: harness) == nil)
    draft.selections[.callHistory] = MCPResourceSelection(
      resourceIDs: ["synthetic"], fields: ["incoming"])
    let success = await model.saveLocalAccess(
      draft, harness: harness, identity: identity, original: original)
    #expect(success)
    #expect(model.localIdentity(for: harness) == identity)
    #expect(model.effectiveLocalSources(for: harness) == [.messages, .callHistory])
    #expect(store.reload().remote.isEmpty)
    #expect(try receipts.receipt(for: harness)?.assistantIdentity == identity)
  }
}
