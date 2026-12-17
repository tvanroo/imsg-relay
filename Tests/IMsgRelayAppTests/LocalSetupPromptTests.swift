import CryptoKit
import Foundation
import RelayMCP
import RelayReadModel
import Testing

@testable import IMsgRelayApp

@MainActor
@Suite("Local one-time setup")
struct LocalSetupPromptTests {
  private final class Clipboard {
    var prompt = ""
    var accept = true

    var code: String? {
      prompt.split(separator: " ").map(String.init).first { UUID(uuidString: $0) != nil }
    }
  }

  private func fixture(_ root: URL, harness: HarnessID, board: Clipboard) throws
    -> RelayMCPViewModel
  {
    let target = root.appendingPathComponent(harness.candidateConfigRelativePath)
    try FileManager.default.createDirectory(
      at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
    let store = MCPPolicyStore.appStore(at: root.appendingPathComponent("policy.json"))
    let model = RelayMCPViewModel(
      policyStore: store,
      harnessService: HarnessInstallerService(
        environment: HarnessEnvironment(
          homeDirectory: root, applicationsDirectory: root.appendingPathComponent("Applications"),
          cliSearchPaths: [])),
      receiptStore: HarnessReceiptStore(fileURL: root.appendingPathComponent("receipts.json")),
      identityStore: DeviceIdentityStore(stateFileURL: root.appendingPathComponent("cloud.json")),
      cloudClient: MockCloudBridgeClient())
    model.localClipboard = LocalSetupClipboard(
      changeCount: { 1 },
      copy: { text, _, _ in
        board.prompt = text
        return board.accept
      })
    let service = LiveReadModelService(
      policyStore: store, tokenCodec: MCPTokenCodec(key: SymmetricKey(size: .bits256)),
      fixtureBackend: InMemoryFixtureReadBackend())
    let socket = MCPLocalSocketServer(
      socketURL: root.appendingPathComponent("mcp.sock"), service: service, policyStore: store,
      localPairing: model.localPairing)
    try #require(socket.start())
    model.localMCPSocketServer = socket
    return model
  }

  private func redeem(_ code: String, root: URL, token: String?) async throws -> Bool {
    let input = Pipe()
    let output = Pipe()
    let request: MCPJSONValue = .object([
      "jsonrpc": .string("2.0"), "id": .int(1), "method": .string("tools/call"),
      "params": .object([
        "name": .string("local_pair"), "arguments": .object(["code": .string(code)]),
      ]),
    ])
    try input.fileHandleForWriting.write(contentsOf: request.serializedData() + Data([10]))
    try input.fileHandleForWriting.close()
    let proxied = await MCPLocalSocketClientProxy.tryRunProxy(
      socketURL: root.appendingPathComponent("mcp.sock"),
      credential: token.flatMap { MCPLocalAssistantCredential(token: $0) },
      inputHandle: input.fileHandleForReading, outputHandle: output.fileHandleForWriting)
    try output.fileHandleForWriting.close()
    try #require(proxied)
    let reply = try #require(try output.fileHandleForReading.readToEnd())
    let leaked = String(decoding: reply, as: UTF8.self).contains(code)
    #expect(!leaked)
    let envelope = try MCPJSONValue.parse(reply)
    return envelope["result"]?["content"] != nil
  }

  @Test(
    "Only the installed launcher redeems the code. Permissions stay separate and survive reconnect.",
    arguments: [HarnessID.claudeDesktop, .codexCLI])
  func install(harness: HarnessID) async throws {
    let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let board = Clipboard()
    let model = try fixture(root, harness: harness, board: board)
    defer { model.localMCPSocketServer?.stop() }
    await model.refreshHarnesses()
    await model.startLocalSetup(harness)
    try #require(model.activePlan?.willModify == true)
    let token = try #require(model.previewAssistantToken)
    #expect(board.prompt.isEmpty)
    await model.installHarness(harness)
    try #require(model.policy.localAssistants.isEmpty)
    let code = try #require(board.code)
    let path = try model.harnessService.environment.resolveTargetPath(for: harness)
    let config = try Data(contentsOf: path)
    let leaked =
      board.prompt.contains(token) || String(decoding: config, as: UTF8.self).contains(code)
    #expect(!leaked)
    #expect(board.prompt.contains("local_pair"))
    #expect(board.prompt.contains("sources_list"))
    #expect(try await !redeem(code, root: root, token: nil))
    #expect(try await !redeem(code, root: root, token: UUID().uuidString))
    #expect(try await redeem(code, root: root, token: token))
    #expect(try await !redeem(code, root: root, token: token))
    let identity = try #require(model.localIdentity(for: harness))
    #expect(identity == .local(token: token))
    #expect(model.effectiveLocalSources(for: harness).isEmpty)
    model.policy = try model.policyStore.update {
      $0.local = [.messages]
      try $0.setLocalReadSources([.messages], for: identity)
    }
    let original = model.policy
    await model.startLocalSetup(harness)
    let next = try #require(board.code)
    #expect(try await redeem(next, root: root, token: token))
    let reloaded = MCPPolicyStore.appStore(at: model.policyStore.fileURL).snapshot()
    #expect(reloaded == original)
    #expect(reloaded.localReadSources(for: identity) == [.messages])
    let unchanged = try Data(contentsOf: path) == config
    #expect(unchanged)
    await model.startLocalSetup(harness)
    let stale = try #require(board.code)
    model.revokeLocalAccess(harness)
    #expect(try await !redeem(stale, root: root, token: token))
    #expect(model.policy.localAssistants.isEmpty)
  }

  @Test(
    "Unsafe or changed client config and failed clipboard writes leave a new launcher unregistered")
  func invalidSetup() async throws {
    let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let board = Clipboard()
    let model = try fixture(root, harness: .claudeDesktop, board: board)
    defer { model.localMCPSocketServer?.stop() }
    await model.refreshHarnesses()
    await model.startLocalSetup(.claudeDesktop)
    let token = try #require(model.previewAssistantToken)
    board.accept = false
    await model.installHarness(.claudeDesktop)
    let failed = try #require(board.code)
    #expect(try await !redeem(failed, root: root, token: token))
    #expect(model.policy.localAssistants.isEmpty)
    board.accept = true
    await model.startLocalSetup(.claudeDesktop)
    let updated = try #require(model.previewAssistantToken)
    await model.installHarness(.claudeDesktop)
    let code = try #require(board.code)
    let target = try model.harnessService.environment.resolveTargetPath(for: .claudeDesktop)
    try Data("{}".utf8).write(to: target)
    #expect(try await !redeem(code, root: root, token: updated))
    #expect(model.policy.localAssistants.isEmpty)
  }
}
