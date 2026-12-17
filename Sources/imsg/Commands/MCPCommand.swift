import Commander
import Foundation
import IMsgRPC
import RelayCore
import RelayMCP
import RelayReadModel

enum MCPCommandError: Error, CustomStringConvertible {
  case invalidFixtureDirectory(String)
  case missingAssistantCredential
  case customLivePolicy

  var description: String {
    switch self {
    case .customLivePolicy:
      return "Live reads use your Mac Relay permissions. Use --policy-path only with --fixture-dir."
    case .missingAssistantCredential:
      return
        "Catalog 2 requires MAC_RELAY_MCP_ASSISTANT_TOKEN from this assistant’s Mac Relay setup."
    case .invalidFixtureDirectory(let path):
      return "Fixture directory does not exist or is not a directory: \(path)"
    }
  }
}

enum MCPCommand {
  static let spec = CommandSpec(
    name: "mcp",
    abstract: "Run local MCP stdio server for approved Mac sources",
    discussion: """
      Call sources_list first. Search only approved sources. Catalog 2 requires an assistant token
      in MAC_RELAY_MCP_ASSISTANT_TOKEN. Keep it private. Selected folders require the running Mac app.
      """,
    signature: CommandSignatures.withRuntimeFlags(
      CommandSignature(
        options: [
          .make(
            label: "catalogRevision",
            names: [.long("catalog-revision")],
            help:
              "Use 1 for the original six sources (default) or 2 for per-assistant access to 13 sources"
          ),
          .make(
            label: "policyPath",
            names: [.long("policy-path")],
            help:
              "Optional policy for offline fixtures. Live reads always use the Mac Relay policy."
          ),
          .make(
            label: "fixtureDir",
            names: [.long("fixture-dir")],
            help: "Optional offline fixture directory for deterministic MCP testing"
          ),
        ]
      )
    ),
    usageExamples: [
      "imsg mcp",
      "imsg mcp --catalog-revision 2",
      "imsg mcp --policy-path /tmp/mcp-policy.json --fixture-dir /tmp/fixtures",
    ]
  ) { values, runtime in
    try await run(values: values, runtime: runtime)
  }

  static func credential(
    values: ParsedValues, environment: [String: String]
  ) throws -> MCPLocalAssistantCredential? {
    let revisions = values.optionValues("catalogRevision")
    switch revisions {
    case [], ["1"]: return nil
    case ["2"]:
      guard let raw = environment["MAC_RELAY_MCP_ASSISTANT_TOKEN"],
        let credential = MCPLocalAssistantCredential(token: raw)
      else { throw MCPCommandError.missingAssistantCredential }
      return credential
    default: throw ParsedValuesError.invalidOption("catalog-revision")
    }
  }

  static func run(
    values: ParsedValues,
    runtime: RuntimeOptions,
    inputHandle: FileHandle = .standardInput,
    outputHandle: FileHandle = .standardOutput,
    errorHandle: FileHandle = .standardError,
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) async throws {
    let credential = try credential(values: values, environment: environment)
    let hasFixtureDir = values.option("fixtureDir") != nil

    if !hasFixtureDir, let path = values.option("policyPath") {
      let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { throw ParsedValuesError.invalidOption("policy-path") }
      let file = URL(fileURLWithPath: NSString(string: trimmed).expandingTildeInPath)
      guard file.standardizedFileURL == RelayCorePaths.mcpPolicyFile.standardizedFileURL else {
        throw MCPCommandError.customLivePolicy
      }
    }

    // When running live against the default Mac Relay policy, proxy through the running
    // Mac Relay.app's owner-only (0600) Unix socket if available so local harnesses inherit
    // Mac Relay.app's macOS Keychain ACLs (Immich API key), Local Network permission, and TCC grants.
    if !hasFixtureDir {
      if await MCPLocalSocketClientProxy.tryRunProxy(
        socketURL: RelayCorePaths.mcpLocalSocket,
        credential: credential,
        inputHandle: inputHandle,
        outputHandle: outputHandle
      ) {
        return
      }
    }

    let policyURL: URL
    if hasFixtureDir, let rawPolicyPath = values.option("policyPath") {
      let trimmed = rawPolicyPath.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else {
        throw ParsedValuesError.invalidOption("policy-path")
      }
      policyURL = URL(fileURLWithPath: NSString(string: trimmed).expandingTildeInPath)
    } else {
      policyURL = RelayCorePaths.mcpPolicyFile
    }

    let policyStore = MCPPolicyStore(fileURL: policyURL)
    let service: any ReadModelServiceProtocol
    if let rawFixtureDir = values.option("fixtureDir") {
      let trimmed = rawFixtureDir.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else {
        throw ParsedValuesError.invalidOption("fixture-dir")
      }
      let expanded = NSString(string: trimmed).expandingTildeInPath
      var isDir: ObjCBool = false
      guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue
      else {
        throw MCPCommandError.invalidFixtureDirectory(trimmed)
      }
      let fixtureURL = URL(fileURLWithPath: expanded, isDirectory: true)
      let backend = try FixtureDirectoryLoader.load(from: fixtureURL)
      service = LiveReadModelService(
        policyStore: policyStore,
        tccChecker: StaticTCCAuthorizationChecker(),
        fixtureBackend: backend
      )
    } else {
      service = LiveReadModelService.makeLive(policyStore: policyStore, allowAppBookmarks: false)
    }

    let server = MCPServer(
      service: service,
      policyStore: policyStore,
      caller: credential?.caller ?? .local,
      configuration: MCPServerConfiguration(
        serverName: "Mac Relay",
        serverVersion: IMsgVersion.current
      )
    )
    let transport = MCPStdioTransport(
      server: server,
      inputHandle: inputHandle,
      outputHandle: outputHandle,
      errorHandle: errorHandle,
      verbose: runtime.verbose
    )
    await transport.run()
  }
}
