import Foundation
import Testing

@testable import RelayMCP

private struct HarnessTestFixture {
  let root: URL
  let environment: HarnessEnvironment
  let service: HarnessInstallerService

  init(
    cliOverrides: [String: URL] = [:],
    pathOverrides: [HarnessID: URL] = [:],
    processRunner: any ProcessRunning = FoundationProcessRunner(),
    fileInspector: any FileMetadataInspecting = POSIXFileMetadataInspector()
  ) throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("mac-relay-harness-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    self.root = root
    self.environment = HarnessEnvironment(
      homeDirectory: root,
      applicationsDirectory: root.appendingPathComponent("Applications", isDirectory: true),
      relayExecutableURL: URL(fileURLWithPath: "/Applications/Mac Relay.app/Contents/MacOS/imsg"),
      pathOverrides: pathOverrides,
      cliExecutableOverrides: cliOverrides,
      cliSearchPaths: []
    )
    self.service = HarnessInstallerService(
      environment: environment,
      processRunner: processRunner,
      fileInspector: fileInspector
    )
  }

  func cleanup() { try? FileManager.default.removeItem(at: root) }

  @discardableResult
  func writeTarget(for harness: HarnessID, content: String, permissions: Int? = nil) throws -> URL {
    let target = try environment.resolveTargetPath(for: harness)
    try FileManager.default.createDirectory(
      at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
    try content.write(to: target, atomically: true, encoding: .utf8)
    if let permissions {
      try FileManager.default.setAttributes(
        [.posixPermissions: permissions], ofItemAtPath: target.path)
    }
    return target
  }

  func populatedContent(for harness: HarnessID) -> String {
    switch harness {
    case .codexCLI:
      return """
        # Global Codex settings
        model = "gpt-5"

        # Existing unrelated MCP server
        [mcp_servers.other]
        command = "/usr/local/bin/other-mcp"
        args = ["--stdio"]
        """
    case .openClaw:
      return "{\"gateway\":{\"mode\":\"local\",\"port\":18789},"
        + "\"mcp\":{\"servers\":{\"other\":{\"command\":\"/usr/local/bin/other\",\"args\":[]}}}}\n"
    case .vsCodeCopilot:
      return
        "{\"servers\":{\"other\":{\"type\":\"stdio\",\"command\":\"/usr/local/bin/other\",\"args\":[]}}}\n"
    case .claudeCode:
      return "{\"userID\":\"usr_synthetic_001\","
        + "\"oauthAccount\":{\"accountUuid\":\"00000000-0000-4000-8000-000000000001\"},"
        + "\"projects\":{\"/tmp/demo\":{\"allowedTools\":[\"Read\"]}},"
        + "\"mcpServers\":{\"other\":{\"command\":\"/usr/local/bin/other\",\"args\":[]}}}\n"
    case .claudeDesktop, .cursor, .antigravity, .geminiCLI, .windsurf:
      return
        "{\"theme\":\"dark\",\"mcpServers\":{\"other\":{\"command\":\"/usr/local/bin/other\",\"args\":[]}}}\n"
    }
  }

  func conflictingContent(for harness: HarnessID) -> String {
    switch harness {
    case .codexCLI:
      return "[mcp_servers.\"mac-relay\"]\ncommand = \"/opt/legacy/imsg\"\nargs = [\"rpc\"]\n"
    case .openClaw:
      return "{\"gateway\":{\"mode\":\"local\"},"
        + "\"mcp\":{\"servers\":{\"mac-relay\":{\"command\":\"/opt/legacy/imsg\",\"args\":[\"rpc\"]}}}}\n"
    case .vsCodeCopilot:
      return "{\"servers\":{\"mac-relay\":{\"command\":\"/opt/legacy/imsg\",\"args\":[\"mcp\"]}}}\n"
    default:
      return "{\"mcpServers\":{\"mac-relay\":"
        + "{\"command\":\"/opt/legacy/imsg\",\"args\":[\"mcp\"],\"env\":{\"API_KEY\":\"secret-token\"}}}}\n"
    }
  }
}

private final class MockProcessRunner: ProcessRunning, @unchecked Sendable {
  struct Invocation: Equatable, Sendable {
    let executablePath: String
    let arguments: [String]
    let stdinData: Data?
  }

  private let lock = NSLock()
  private var recorded: [Invocation] = []
  private let handler: @Sendable (Invocation) -> ProcessExecutionResult

  init(handler: @escaping @Sendable (Invocation) -> ProcessExecutionResult) {
    self.handler = handler
  }

  var invocations: [Invocation] {
    lock.withLock { recorded }
  }

  func run(
    executableURL: URL,
    arguments: [String],
    environment _: [String: String]?,
    stdinData: Data?
  ) async throws -> ProcessExecutionResult {
    let item = Invocation(
      executablePath: executableURL.path, arguments: arguments, stdinData: stdinData)
    lock.withLock { recorded.append(item) }
    return handler(item)
  }
}

private struct ForeignOwnerInspector: FileMetadataInspecting {
  let base = POSIXFileMetadataInspector()

  func lstatItem(at path: String) throws -> FileStatSnapshot? {
    guard let real = try base.lstatItem(at: path) else { return nil }
    return FileStatSnapshot(
      isSymlink: real.isSymlink, isDirectory: real.isDirectory, isRegularFile: real.isRegularFile,
      uid: 99999, mode: real.mode, inode: real.inode)
  }

  func isWritable(at path: String) -> Bool { base.isWritable(at: path) }
  func currentUID() -> UInt32 { 501 }
}

@Suite("Harness Installer Matrix (All 9 Adapters)")
struct HarnessInstallerMatrixTests {
  @Test("All 9 adapters cover 6 families with expected metadata")
  func taxonomyCoverage() {
    #expect(HarnessID.allCases.count == 9 && Set(HarnessID.allCases.map(\.family)).count == 6)
    let cli = HarnessID.allCases.filter(\.supportsAutoCLI)
    #expect(Set(cli) == [.claudeCode, .codexCLI, .antigravity, .openClaw])
    #expect(!HarnessID.vsCodeCopilot.supportsAutoCLI)
  }

  @Test(
    "Clean install, idempotent x2, undo x2 across all 9 harnesses", arguments: HarnessID.allCases)
  func cleanInstallAndDoubleUndo(harness: HarnessID) async throws {
    let fixture = try HarnessTestFixture()
    defer { fixture.cleanup() }

    let initial = await fixture.service.detectStatus(for: harness)
    #expect(initial.status == .notInstalled)

    let plan = try await fixture.service.previewInstall(for: harness)
    #expect(
      plan.willModify && plan.conflictReason == nil && plan.redactedDiff.contains("mac-relay"))

    let first = try await fixture.service.install(for: harness)
    #expect(
      first.plan.willModify && first.receipt != nil && first.receipt?.previousEntryJSONOrTOML == nil
    )

    let configured = await fixture.service.detectStatus(for: harness)
    #expect(configured.status == .configured)

    let attrs = try FileManager.default.attributesOfItem(atPath: configured.targetPath.path)
    #expect((attrs[.posixPermissions] as? Int) == 0o600)

    let second = try await fixture.service.install(for: harness)
    #expect(!second.plan.willModify && second.receipt == nil)

    let receipt = try #require(first.receipt)
    let undo1 = try await fixture.service.undo(receipt: receipt)
    #expect(undo1.modified && !undo1.restoredPreviousEntry)

    let afterUndo = await fixture.service.detectStatus(for: harness)
    #expect(afterUndo.status == .availableNotConfigured)

    let undo2 = try await fixture.service.undo(receipt: receipt)
    #expect(!undo2.modified)
  }

  @Test(
    "Populated config preserves unrelated servers, auth, comments, and mode",
    arguments: HarnessID.allCases)
  func populatedPreservation(harness: HarnessID) async throws {
    let fixture = try HarnessTestFixture()
    defer { fixture.cleanup() }

    let target = try fixture.writeTarget(
      for: harness, content: fixture.populatedContent(for: harness), permissions: 0o640)

    let outcome = try await fixture.service.install(for: harness)
    let afterInstall = try String(contentsOf: target, encoding: .utf8)
    #expect(afterInstall.contains("other"))
    if harness == .codexCLI {
      #expect(afterInstall.contains("# Global Codex settings"))
      #expect(afterInstall.contains("# Existing unrelated MCP server"))
    } else if harness == .claudeCode {
      #expect(afterInstall.contains("usr_synthetic_001"))
      #expect(afterInstall.contains("allowedTools"))
    } else if harness == .vsCodeCopilot {
      #expect(afterInstall.contains("\"stdio\""))
    }
    let attrs = try FileManager.default.attributesOfItem(atPath: target.path)
    #expect((attrs[.posixPermissions] as? Int) == 0o640)

    _ = try await fixture.service.undo(receipt: try #require(outcome.receipt))
    let afterUndo = try String(contentsOf: target, encoding: .utf8)
    #expect(afterUndo.contains("other"))
    #expect(!afterUndo.contains("mac-relay"))
  }

  @Test("Malformed config rejected cleanly without overwriting", arguments: HarnessID.allCases)
  func malformedRejected(harness: HarnessID) async throws {
    let fixture = try HarnessTestFixture()
    defer { fixture.cleanup() }

    let corrupt =
      harness.configFormat == .toml
      ? "[mcp_servers\nbroken = \"unterminated" : "{ \"mcpServers\": ["
    let target = try fixture.writeTarget(for: harness, content: corrupt)

    let detected = await fixture.service.detectStatus(for: harness)
    guard case .error = detected.status else {
      Issue.record("Expected error status for malformed \(harness.rawValue)")
      return
    }

    await #expect(throws: HarnessInstallerError.self) {
      _ = try await fixture.service.install(for: harness)
    }
    #expect(try String(contentsOf: target, encoding: .utf8) == corrupt)
  }

  @Test("Symlink target rejected cleanly", arguments: HarnessID.allCases)
  func symlinkRejected(harness: HarnessID) async throws {
    let fixture = try HarnessTestFixture()
    defer { fixture.cleanup() }

    let target = try fixture.environment.resolveTargetPath(for: harness)
    try FileManager.default.createDirectory(
      at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
    let decoy = fixture.root.appendingPathComponent("decoy-\(harness.rawValue)")
    try "do-not-touch".write(to: decoy, atomically: true, encoding: .utf8)
    try FileManager.default.createSymbolicLink(at: target, withDestinationURL: decoy)

    await #expect(throws: HarnessInstallerError.self) {
      _ = try await fixture.service.install(for: harness)
    }
    #expect(try String(contentsOf: decoy, encoding: .utf8) == "do-not-touch")
  }

  @Test("Concurrent modification preimage conflict rejected", arguments: HarnessID.allCases)
  func preimageConflictRejected(harness: HarnessID) async throws {
    let fixture = try HarnessTestFixture()
    defer { fixture.cleanup() }

    let target = try fixture.writeTarget(
      for: harness, content: fixture.populatedContent(for: harness))

    let oldHash = try fixture.service.currentPreimageSHA256(for: harness)
    let concurrent =
      harness.configFormat == .toml
      ? "model = \"concurrent-edit\"\n"
      : "{ \"concurrent\": true }\n"
    try concurrent.write(to: target, atomically: true, encoding: .utf8)

    await #expect(throws: HarnessInstallerError.atomicWrite(.preimageMismatch)) {
      _ = try await fixture.service.install(for: harness, expectedPreimageSHA256: oldHash)
    }
    #expect(try String(contentsOf: target, encoding: .utf8) == concurrent)
  }

  @Test(
    "Conflicting mac-relay entry detected without overwriting; explicit replace + undo restores",
    arguments: HarnessID.allCases)
  func conflictDetectionAndSafeRestore(harness: HarnessID) async throws {
    let fixture = try HarnessTestFixture()
    defer { fixture.cleanup() }

    let original = fixture.conflictingContent(for: harness)
    let target = try fixture.writeTarget(for: harness, content: original)

    let status = await fixture.service.detectStatus(for: harness)
    guard case .conflict = status.status else {
      Issue.record("Expected conflict status for \(harness.rawValue), got \(status.status)")
      return
    }

    let plan = try await fixture.service.previewInstall(for: harness, replaceConflicting: false)
    #expect(!plan.willModify)
    #expect(plan.conflictReason != nil)

    await #expect(throws: HarnessInstallerError.self) {
      _ = try await fixture.service.install(for: harness, replaceConflicting: false)
    }
    #expect(try String(contentsOf: target, encoding: .utf8) == original)

    let replacePlan = try await fixture.service.previewInstall(
      for: harness, replaceConflicting: true)
    #expect(replacePlan.willModify)
    #expect(!replacePlan.redactedDiff.contains("secret-token"))

    let replaced = try await fixture.service.install(for: harness, replaceConflicting: true)
    let receipt = try #require(replaced.receipt)
    #expect(receipt.previousEntryJSONOrTOML != nil)

    let undo1 = try await fixture.service.undo(receipt: receipt)
    #expect(undo1.modified)
    #expect(undo1.restoredPreviousEntry)
    let afterRestore = await fixture.service.detectStatus(for: harness)
    guard case .conflict = afterRestore.status else {
      Issue.record("Expected restored conflict status after undo for \(harness.rawValue)")
      return
    }

    let undo2 = try await fixture.service.undo(receipt: receipt)
    #expect(!undo2.modified)
  }
}

@Suite("Harness Edge Cases, CLI Adapters, and MCP Probe")
struct HarnessEdgeAndProbeTests {
  @Test("Read-only target and foreign ownership are rejected")
  func readOnlyAndForeignOwnership() async throws {
    let fixture = try HarnessTestFixture()
    defer { fixture.cleanup() }

    let target = try fixture.environment.resolveTargetPath(for: .cursor)
    try FileManager.default.createDirectory(
      at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
    try "{}\n".write(to: target, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: target.path)
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
    }

    await #expect(throws: HarnessInstallerError.atomicWrite(.readOnlyTarget(target.path))) {
      _ = try await fixture.service.install(for: .cursor)
    }

    let foreignFixture = try HarnessTestFixture(fileInspector: ForeignOwnerInspector())
    defer { foreignFixture.cleanup() }
    let foreignTarget = try foreignFixture.environment.resolveTargetPath(for: .cursor)
    try FileManager.default.createDirectory(
      at: foreignTarget.deletingLastPathComponent(), withIntermediateDirectories: true)
    try "{}\n".write(to: foreignTarget, atomically: true, encoding: .utf8)

    await #expect(throws: HarnessInstallerError.self) {
      _ = try await foreignFixture.service.install(for: .cursor)
    }
  }

  @Test("OpenClaw remote Gateway refused; local Gateway accepted")
  func openClawRemoteGatewayRefused() async throws {
    let fixture = try HarnessTestFixture()
    defer { fixture.cleanup() }

    let target = try fixture.environment.resolveTargetPath(for: .openClaw)
    try FileManager.default.createDirectory(
      at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
    try """
    { "gateway": { "mode": "remote", "remote": { "url": "https://gateway.example.invalid" } } }
    """.write(to: target, atomically: true, encoding: .utf8)

    let status = await fixture.service.detectStatus(for: .openClaw)
    guard case .unsupportedRemote = status.status else {
      Issue.record("Expected unsupportedRemote status, got \(status.status)")
      return
    }
    await #expect(throws: HarnessInstallerError.self) {
      _ = try await fixture.service.install(for: .openClaw)
    }
  }

  @Test("VS Code Copilot uses user profile with type=stdio and refuses workspace .vscode/mcp.json")
  func vsCodeWorkspaceRefused() async throws {
    let workspacePath = FileManager.default.temporaryDirectory
      .appendingPathComponent("demo-repo/.vscode/mcp.json")
    let fixture = try HarnessTestFixture(pathOverrides: [.vsCodeCopilot: workspacePath])
    defer { fixture.cleanup() }

    await #expect(throws: HarnessInstallerError.workspaceConfigRefused(workspacePath)) {
      _ = try await fixture.service.previewInstall(for: .vsCodeCopilot)
    }
    await #expect(throws: HarnessInstallerError.workspaceConfigRefused(workspacePath)) {
      _ = try await fixture.service.install(for: .vsCodeCopilot)
    }
  }

  @Test("Antigravity never double-writes legacy config file")
  func antigravitySingleCanonicalFile() async throws {
    let fixture = try HarnessTestFixture()
    defer { fixture.cleanup() }

    let legacyPath = fixture.root.appendingPathComponent(".gemini/antigravity/mcp_config.json")
    try FileManager.default.createDirectory(
      at: legacyPath.deletingLastPathComponent(), withIntermediateDirectories: true)
    try "{\"mcpServers\":{\"legacy\":{}}}\n".write(
      to: legacyPath, atomically: true, encoding: .utf8)

    _ = try await fixture.service.install(for: .antigravity)
    let canonical = try fixture.environment.resolveTargetPath(for: .antigravity)
    #expect(FileManager.default.fileExists(atPath: canonical.path))
    #expect(
      try String(contentsOf: legacyPath, encoding: .utf8) == "{\"mcpServers\":{\"legacy\":{}}}\n")
  }

  @Test("CLI-assisted adapters invoke expected argv vectors without shell")
  func cliAssistedAdapters() async throws {
    let runner = MockProcessRunner { invocation in
      ProcessExecutionResult(
        exitCode: 0,
        stdout: Data("ok: \(invocation.arguments.joined(separator: " "))\n".utf8),
        stderr: Data()
      )
    }
    let overrides: [String: URL] = [
      "claude": URL(fileURLWithPath: "/usr/local/bin/claude"),
      "codex": URL(fileURLWithPath: "/usr/local/bin/codex"),
      "agy": URL(fileURLWithPath: "/usr/local/bin/agy"),
      "openclaw": URL(fileURLWithPath: "/usr/local/bin/openclaw"),
    ]
    let fixture = try HarnessTestFixture(cliOverrides: overrides, processRunner: runner)
    defer { fixture.cleanup() }

    let claudeOutcome = try await fixture.service.install(for: .claudeCode, preferCLI: true)
    #expect(claudeOutcome.usedCLI)
    let codexOutcome = try await fixture.service.install(for: .codexCLI, preferCLI: true)
    #expect(!codexOutcome.usedCLI)
    #expect(codexOutcome.cliProbeSummary != nil)
    let agyProbe = await fixture.service.probeClientRegistration(for: .antigravity)
    guard case .passed = agyProbe else {
      Issue.record("Expected passed probe for agy mcp")
      return
    }
    let openClawOutcome = try await fixture.service.install(for: .openClaw, preferCLI: true)
    #expect(openClawOutcome.usedCLI)

    let allArgvs = runner.invocations.map(\.arguments)
    let claudeArgs = [
      "mcp", "add", "--scope", "user", "--transport", "stdio", "mac-relay", "--",
      "/Applications/Mac Relay.app/Contents/MacOS/imsg", "mcp",
    ]
    #expect(allArgvs.contains(claudeArgs))
    #expect(
      allArgvs.contains(["mcp", "list"]) && allArgvs.contains(["mcp"])
        && allArgvs.contains(["doctor"]))
  }

  @Test("HarnessProbe verifies both server/discover and legacy initialize flows")
  func mcpProbeFlows() async throws {
    let runner = MockProcessRunner { invocation in
      let lines =
        String(data: invocation.stdinData ?? Data(), encoding: .utf8)?
        .components(separatedBy: .newlines)
        .filter { !$0.isEmpty } ?? []
      let responses = lines.compactMap { line -> String? in
        guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
          let id = obj["id"] as? Int,
          let method = obj["method"] as? String
        else { return nil }
        switch method {
        case "server/discover", "initialize":
          return
            "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"serverInfo\":{\"name\":\"mac-relay\"}}}"
        case "tools/list":
          return
            "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"tools\":[{\"name\":\"sources_list\"},{\"name\":\"items_list\"}]}}"
        case "tools/call":
          return
            "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"structuredContent\":{\"items\":[{\"id\":\"item.1\"}]}}}"
        default:
          return nil
        }
      }
      return ProcessExecutionResult(
        exitCode: 0, stdout: Data((responses.joined(separator: "\n") + "\n").utf8), stderr: Data())
    }

    let fixture = try HarnessTestFixture(processRunner: runner)
    defer { fixture.cleanup() }

    let modern = try await fixture.service.probeServer(profile: .serverDiscover, source: "messages")
    #expect(modern.passed && modern.serverName == "mac-relay" && modern.itemCount == 1)
    #expect(modern.discoveredTools.contains("items_list"))

    let legacy = try await fixture.service.probeServer(
      profile: .legacyInitialize, source: "messages")
    #expect(legacy.passed && legacy.itemCount == 1)
  }
}
