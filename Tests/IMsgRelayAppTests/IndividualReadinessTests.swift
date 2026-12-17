import Foundation
import RelayMCP
import RelayReadModel
import Testing

@testable import IMsgRelayApp

@MainActor
struct IndividualReadinessTests {
  private func fixture(_ root: URL) -> RelayMCPViewModel {
    RelayMCPViewModel(
      policyStore: MCPPolicyStore(fileURL: root.appendingPathComponent("policy.json")),
      receiptStore: HarnessReceiptStore(fileURL: root.appendingPathComponent("receipts.json")),
      identityStore: DeviceIdentityStore(stateFileURL: root.appendingPathComponent("cloud.json")),
      cloudClient: MockCloudBridgeClient(), tccChecker: StaticTCCAuthorizationChecker())
  }

  @Test func localSetupDistinguishesSharedAndIndividualPermissions() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = fixture(root)
    model.policy = MCPPolicySnapshot(local: [.messages, .folders])
    #expect(model.localReadSummary(for: .messages).contains("share read access"))
    #expect(!model.localReadSummary(for: .folders).contains("share read access"))
    try model.policy.enableIndividualLocalAccess()
    #expect(model.localReadSummary(for: .messages).contains("Set up a local assistant"))
    let first = MCPAssistantIdentity.local(token: UUID().uuidString)
    let second = MCPAssistantIdentity.local(token: UUID().uuidString)
    for (harness, identity) in [(HarnessID.claudeDesktop, first), (.codexCLI, second)] {
      model.policy.localAssistants[harness.rawValue] = identity
      model.harnessDetections.append(
        HarnessDetectionResult(
          harness: harness, status: .configured, targetPath: root,
          cliAvailable: true, appInstalled: true, assistantIdentity: identity))
    }
    #expect(model.localReadSummary(for: .messages).contains("No configured local assistant"))
    try model.policy.setLocalReadSources([.messages], for: first)
    #expect(model.localReadSummary(for: .messages).contains("One local assistant"))
    try model.policy.setLocalReadSources([.messages], for: second)
    #expect(model.localReadSummary(for: .messages).contains("2 local assistants"))
    model.harnessDetections.removeLast()
    #expect(model.localReadSummary(for: .messages).contains("One local assistant"))
    try model.policy.setLocalReadSources([], for: first)
    #expect(model.localReadSummary(for: .messages).contains("No configured local assistant"))
  }

  @Test(arguments: [false, true])
  func assistantFolderEditsInvalidateSetup(_ remote: Bool) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = fixture(root)
    let id = UUID().uuidString
    var draft = AssistantDraft()
    draft.addedFolders[id] = Data([1])
    draft.selections[.folders] = MCPResourceSelection(resourceIDs: [id])
    model.sourceReadiness[.folders] = SourceReadiness(.configure, "Choose a folder")
    model.tccStatuses[.folders] = .notDetermined
    let other = SourceReadiness(.reachable, "Store readable")
    model.sourceReadiness[.messages] = other
    model.tccStatuses[.messages] = .authorized
    try draft.prepare(&model.policy, remote: remote)
    #expect(model.sourceReadiness[.folders] == nil)
    #expect(model.tccStatuses[.folders] == nil)
    for replacement in [Data([2]), nil] {
      let observation = SourceReadiness(.ready, "Accessible")
      model.sourceReadiness[.folders] = observation
      model.tccStatuses[.folders] = .authorized
      model.policy.local.insert(.messages)
      #expect(model.sourceReadiness[.folders] == observation)
      #expect(model.tccStatuses[.folders] == .authorized)
      model.policy.folderBookmarks[id] = replacement
      #expect(model.sourceReadiness[.folders] == nil)
      #expect(model.tccStatuses[.folders] == nil)
    }
    #expect(model.sourceReadiness[.messages] == other)
    #expect(model.tccStatuses[.messages] == .authorized)
  }
}
