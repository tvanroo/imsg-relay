import Foundation
import RelayReadModel
import Testing

@testable import RelayMCP

@Suite("Expanded local assistant installation")
struct ExpandedHarnessInstallerTests {
  private struct Fixture {
    let root: URL
    let service: HarnessInstallerService

    init(runner: any ProcessRunning = FoundationProcessRunner()) throws {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      self.root = root
      self.service = HarnessInstallerService(
        environment: HarnessEnvironment(
          homeDirectory: root, applicationsDirectory: root, cliSearchPaths: []),
        processRunner: runner)
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }
  }

  @Test("Opt-in, redaction, credential replacement and downgrade", arguments: HarnessID.allCases)
  func catalogChange(harness: HarnessID) async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let service = fixture.service
    let legacy = try await service.install(for: harness)
    let target = legacy.plan.targetPath
    try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: target.path)
    let first = UUID().uuidString.lowercased()
    let second = UUID().uuidString.lowercased()

    let plan = try await service.previewInstall(for: harness, assistantToken: first)
    #expect(plan.willModify && plan.redactedDiff.contains("--catalog-revision"))
    #expect(plan.redactedDiff.contains("<redacted>"))
    #expect(!plan.redactedDiff.contains(first))

    let expanded = try await service.install(for: harness, preferCLI: true, assistantToken: first)
    #expect(!expanded.usedCLI && expanded.plan == plan)
    let receipt = try #require(expanded.receipt)
    let attrs = try FileManager.default.attributesOfItem(atPath: target.path)
    #expect((attrs[.posixPermissions] as? Int) == 0o600)
    let detection = await service.detectStatus(for: harness)
    #expect(detection.status == .configured)
    #expect(detection.assistantIdentity == .local(token: first))
    let config = try String(contentsOf: target, encoding: .utf8)
    #expect(config.contains("MAC_RELAY_MCP_ASSISTANT_TOKEN"))
    #expect(config.contains(first) && config.contains("--catalog-revision"))
    let repeated = try await service.install(for: harness, assistantToken: first)
    #expect(!repeated.plan.willModify && repeated.receipt == nil)

    let changed = try await service.install(for: harness, assistantToken: second)
    #expect(
      !changed.plan.redactedDiff.contains(first) && !changed.plan.redactedDiff.contains(second))
    let latest = try #require(changed.receipt).preservingOriginalEntry(from: receipt)
    #expect(latest.assistantIdentity == .local(token: second))
    let encoded = String(decoding: try JSONEncoder().encode(latest), as: UTF8.self)
    #expect(!encoded.contains(first) && !encoded.contains(second))

    await #expect(throws: HarnessInstallerError.self) {
      _ = try await service.undo(receipt: receipt)
    }
    let downgrade = try await service.install(for: harness)
    #expect(downgrade.plan.willModify && !downgrade.plan.redactedDiff.contains(second))
    let restored = await service.detectStatus(for: harness)
    #expect(restored.status == .configured && restored.assistantIdentity == nil)
    let legacyConfig = try String(contentsOf: target, encoding: .utf8)
    #expect(!legacyConfig.contains(second) && !legacyConfig.contains("--catalog-revision"))
    let downReceipt = try #require(downgrade.receipt)
    #expect(downReceipt.previousEntryJSONOrTOML == nil)
    _ = try await service.undo(receipt: downReceipt)
    let removed = await service.detectStatus(for: harness)
    #expect(removed.status == .availableNotConfigured)
  }

  @Test(
    "Undo restores the original entry after an upgrade", arguments: [HarnessID.codexCLI, .cursor])
  func restoreOriginal(harness: HarnessID) async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let service = fixture.service
    let target = try service.environment.resolveTargetPath(for: harness)
    try FileManager.default.createDirectory(
      at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
    let original =
      harness.configFormat == .toml
      ? "[mcp_servers.mac-relay]\ncommand = \"other-command\"\nargs = []\n"
      : #"{"mcpServers":{"mac-relay":{"command":"other-command","args":[]}}}"#
    try original.write(to: target, atomically: true, encoding: .utf8)
    let legacy = try await service.install(for: harness, replaceConflicting: true)
    let token = UUID().uuidString
    let expanded = try await service.install(for: harness, assistantToken: token)
    let receipt = try #require(expanded.receipt).preservingOriginalEntry(from: legacy.receipt)
    let result = try await service.undo(receipt: receipt)
    #expect(result.restoredPreviousEntry)
    let second = try await service.undo(receipt: receipt)
    #expect(!second.modified)
    let data = try String(contentsOf: target, encoding: .utf8)
    #expect(data.contains("other-command") && !data.contains(token))
  }

  @Test(
    "Reject invalid credentials and modified environments without copying tokens",
    arguments: [HarnessID.codexCLI, .cursor])
  func rejectModified(harness: HarnessID) async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let service = fixture.service
    let invalid = "00000000-0000-1000-8000-000000000000"
    await #expect(throws: HarnessInstallerError.self) {
      _ = try await service.install(for: harness, assistantToken: invalid)
    }
    let token = UUID().uuidString
    let expanded = try await service.install(for: harness, assistantToken: token)
    let target = expanded.plan.targetPath
    let data = try String(contentsOf: target, encoding: .utf8)
      .replacingOccurrences(of: token, with: invalid)
    try data.write(to: target, atomically: true, encoding: .utf8)
    let repair = try await service.previewInstall(for: harness, replaceConflicting: true)
    #expect(!repair.willModify && !repair.redactedDiff.contains(invalid))
    await #expect(throws: HarnessInstallerError.self) {
      _ = try await service.install(for: harness, replaceConflicting: true)
    }
    #expect(try String(contentsOf: target, encoding: .utf8) == data)
  }

  private struct DiscoveryRunner: ProcessRunning {
    let identity: MCPAssistantIdentity
    let answer: String
    func run(
      executableURL: URL, arguments: [String], environment: [String: String]?, stdinData: Data?
    ) async throws -> ProcessExecutionResult {
      let input = String(decoding: stdinData ?? Data(), as: UTF8.self)
      guard executableURL.path == HarnessEnvironment.defaultRelayExecutablePath,
        arguments == ["mcp", "--catalog-revision", "2"], environment?.count == 1,
        let token = environment?["MAC_RELAY_MCP_ASSISTANT_TOKEN"], .local(token: token) == identity,
        !input.contains(token), input.contains("sources_list"), !input.contains("items_list")
      else {
        Issue.record("Expected only the configured discovery command and environment.")
        throw HarnessInstallerError.probeFailed("Unexpected invocation")
      }
      return ProcessExecutionResult(exitCode: 0, stdout: Data(answer.utf8), stderr: Data())
    }
  }

  @Test(
    "Discovery rechecks the exact installed assistant and lists approved sources only",
    arguments: HarnessID.allCases)
  func probeInstalled(harness: HarnessID) async throws {
    let token = UUID().uuidString
    let identity = MCPAssistantIdentity.local(token: token)
    let fixture = try Fixture(
      runner: DiscoveryRunner(
        identity: identity,
        answer: """
          {"jsonrpc":"2.0","id":1,"result":{"structuredContent":{"sources":[
          {"source":"photos","canPreview":false},
          {"source":"mail","canPreview":false,"canReadContent":false}]}}}
          """.replacingOccurrences(of: "\n", with: "")))
    defer { fixture.cleanup() }
    let service = fixture.service
    _ = try await service.install(for: harness, assistantToken: token)
    let discovered = try await service.probeAssistant(for: harness, expectedIdentity: identity)
    #expect(discovered == [.photos, .mail])
    await #expect(throws: HarnessInstallerError.self) {
      _ = try await service.probeAssistant(
        for: harness, expectedIdentity: .local(token: UUID().uuidString))
    }
    _ = try await service.install(for: harness)
    await #expect(throws: HarnessInstallerError.self) {
      _ = try await service.probeAssistant(for: harness, expectedIdentity: identity)
    }
  }

  @Test("A failed discovery cannot echo an assistant token in diagnostics")
  func probeRedaction() async throws {
    let token = UUID().uuidString
    let identity = MCPAssistantIdentity.local(token: token)
    let fixture = try Fixture(
      runner: DiscoveryRunner(
        identity: identity,
        answer: """
          {"jsonrpc":"2.0","id":1,"error":{"message":"\(token)"}}
          """))
    defer { fixture.cleanup() }
    _ = try await fixture.service.install(for: .cursor, assistantToken: token)
    do {
      _ = try await fixture.service.probeAssistant(for: .cursor, expectedIdentity: identity)
      Issue.record("A failed discovery must not appear successful")
    } catch {
      #expect(!error.localizedDescription.contains(token))
    }
  }
}
