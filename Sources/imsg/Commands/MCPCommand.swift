import Commander
import Foundation
import IMsgRPC
import RelayCore
import RelayMCP
import RelayReadModel

enum MCPCommandError: Error, CustomStringConvertible {
  case invalidFixtureDirectory(String)

  var description: String {
    switch self {
    case .invalidFixtureDirectory(let path):
      return "Fixture directory does not exist or is not a directory: \(path)"
    }
  }
}

enum MCPCommand {
  static let spec = CommandSpec(
    name: "mcp",
    abstract: "Run local MCP stdio server for approved Mac sources",
    discussion: nil,
    signature: CommandSignatures.withRuntimeFlags(
      CommandSignature(
        options: [
          .make(
            label: "policyPath",
            names: [.long("policy-path")],
            help:
              "Path to mcp-policy.json (defaults to ~/Library/Application Support/mac-relay/mcp-policy.json)"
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
      "imsg mcp --policy-path /tmp/mcp-policy.json --fixture-dir /tmp/fixtures",
    ]
  ) { values, runtime in
    try await run(values: values, runtime: runtime)
  }

  static func run(
    values: ParsedValues,
    runtime: RuntimeOptions,
    inputHandle: FileHandle = .standardInput,
    outputHandle: FileHandle = .standardOutput,
    errorHandle: FileHandle = .standardError
  ) async throws {
    let hasCustomPolicy = values.option("policyPath") != nil
    let hasFixtureDir = values.option("fixtureDir") != nil

    // When running live against the default Mac Relay policy, proxy through the running
    // Mac Relay.app's owner-only (0600) Unix socket if available so local harnesses inherit
    // Mac Relay.app's macOS Keychain ACLs (Immich API key), Local Network permission, and TCC grants.
    if !hasCustomPolicy && !hasFixtureDir {
      if await MCPLocalSocketClientProxy.tryRunProxy(
        socketURL: RelayCorePaths.mcpLocalSocket,
        inputHandle: inputHandle,
        outputHandle: outputHandle
      ) {
        return
      }
    }

    let policyURL: URL
    if let rawPolicyPath = values.option("policyPath") {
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
      service = LiveReadModelService.makeLive(policyStore: policyStore)
    }

    let server = MCPServer(
      service: service,
      policyStore: policyStore,
      caller: .local,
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
