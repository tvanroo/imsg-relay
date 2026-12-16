import Foundation
import RelayReadModel

// MARK: - Harness Taxonomy

public enum HarnessFamily: String, CaseIterable, Codable, Sendable {
  case claudeDesktop = "1"
  case claudeCode = "2"
  case cursor = "3"
  case codexCLI = "4"
  case gemini = "5"
  case thirdParty = "6"
}

public enum HarnessConfigFormat: String, Codable, Sendable {
  case json
  case toml
}

public enum HarnessID: String, CaseIterable, Codable, Sendable {
  case claudeDesktop
  case claudeCode
  case cursor
  case codexCLI
  case antigravity
  case geminiCLI
  case openClaw
  case windsurf
  case vsCodeCopilot

  public var family: HarnessFamily {
    switch self {
    case .claudeDesktop:
      return .claudeDesktop
    case .claudeCode:
      return .claudeCode
    case .cursor:
      return .cursor
    case .codexCLI:
      return .codexCLI
    case .antigravity, .geminiCLI:
      return .gemini
    case .openClaw, .windsurf, .vsCodeCopilot:
      return .thirdParty
    }
  }

  public var adapterCode: String {
    switch self {
    case .claudeDesktop: return "1"
    case .claudeCode: return "2"
    case .cursor: return "3"
    case .codexCLI: return "4"
    case .antigravity: return "5a"
    case .geminiCLI: return "5b"
    case .openClaw: return "6a"
    case .windsurf: return "6b"
    case .vsCodeCopilot: return "6c"
    }
  }

  public var displayName: String {
    switch self {
    case .claudeDesktop: return "Claude Desktop"
    case .claudeCode: return "Claude Code"
    case .cursor: return "Cursor"
    case .codexCLI: return "Codex CLI"
    case .antigravity: return "Antigravity"
    case .geminiCLI: return "Gemini CLI"
    case .openClaw: return "OpenClaw"
    case .windsurf: return "Windsurf"
    case .vsCodeCopilot: return "VS Code Copilot"
    }
  }

  public var supportsAutoCLI: Bool {
    switch self {
    case .claudeCode, .codexCLI, .antigravity, .openClaw:
      return true
    case .claudeDesktop, .cursor, .geminiCLI, .windsurf, .vsCodeCopilot:
      return false
    }
  }

  public var configFormat: HarnessConfigFormat {
    self == .codexCLI ? .toml : .json
  }

  public var restartHint: String {
    switch self {
    case .claudeDesktop:
      return "Quit and reopen Claude Desktop, then confirm Mac Relay appears in Connectors."
    case .claudeCode:
      return "Start a new Claude Code session or run `claude mcp list` to confirm Mac Relay."
    case .cursor:
      return "Reload Cursor or toggle the Mac Relay server in Cursor Settings -> MCP."
    case .codexCLI:
      return "Start a new Codex CLI session or run `codex mcp list` to verify Mac Relay."
    case .antigravity:
      return "Reload Antigravity or run `agy mcp` to confirm Mac Relay is active."
    case .geminiCLI:
      return "Restart Gemini CLI and run `/mcp` to verify Mac Relay tools."
    case .openClaw:
      return "Reload the local OpenClaw Gateway and run `openclaw doctor` to confirm Mac Relay."
    case .windsurf:
      return "Refresh MCP servers in Windsurf or reopen Windsurf to load Mac Relay."
    case .vsCodeCopilot:
      return "Reload VS Code or run MCP: List Servers to start Mac Relay from user configuration."
    }
  }

  public var candidateConfigRelativePath: String {
    switch self {
    case .claudeDesktop:
      return "Library/Application Support/Claude/claude_desktop_config.json"
    case .claudeCode:
      return ".claude.json"
    case .cursor:
      return ".cursor/mcp.json"
    case .codexCLI:
      return ".codex/config.toml"
    case .antigravity:
      return ".gemini/config/mcp_config.json"
    case .geminiCLI:
      return ".gemini/settings.json"
    case .openClaw:
      return ".openclaw/openclaw.json"
    case .windsurf:
      return ".codeium/windsurf/mcp_config.json"
    case .vsCodeCopilot:
      return "Library/Application Support/Code/User/mcp.json"
    }
  }

  public var cliCommandName: String? {
    switch self {
    case .claudeCode: return "claude"
    case .codexCLI: return "codex"
    case .antigravity: return "agy"
    case .geminiCLI: return "gemini"
    case .openClaw: return "openclaw"
    case .claudeDesktop, .cursor, .windsurf, .vsCodeCopilot:
      return nil
    }
  }

  public var appBundleNames: [String] {
    switch self {
    case .claudeDesktop: return ["Claude.app"]
    case .claudeCode: return []
    case .cursor: return ["Cursor.app"]
    case .codexCLI: return []
    case .antigravity: return ["Antigravity.app"]
    case .geminiCLI: return []
    case .openClaw: return ["OpenClaw.app"]
    case .windsurf: return ["Windsurf.app"]
    case .vsCodeCopilot: return ["Visual Studio Code.app", "Visual Studio Code - Insiders.app"]
    }
  }
}

// MARK: - Status, Plan, Receipt, Outcomes

public enum HarnessStatus: Equatable, Sendable {
  case notInstalled
  case availableNotConfigured
  case configured
  case conflict(String)
  case unsupportedRemote(String)
  case error(String)
}

public struct HarnessDetectionResult: Equatable, Sendable {
  public let harness: HarnessID
  public let status: HarnessStatus
  public let targetPath: URL
  public let cliAvailable: Bool
  public let appInstalled: Bool
  public let assistantIdentity: MCPAssistantIdentity?

  public init(
    harness: HarnessID,
    status: HarnessStatus,
    targetPath: URL,
    cliAvailable: Bool,
    appInstalled: Bool,
    assistantIdentity: MCPAssistantIdentity? = nil
  ) {
    self.harness = harness
    self.status = status
    self.targetPath = targetPath
    self.cliAvailable = cliAvailable
    self.appInstalled = appInstalled
    self.assistantIdentity = assistantIdentity
  }
}

public struct HarnessInstallPlan: Equatable, Sendable {
  public let harness: HarnessID
  public let targetPath: URL
  public let redactedDiff: String
  public let willModify: Bool
  public let conflictReason: String?

  public init(
    harness: HarnessID,
    targetPath: URL,
    redactedDiff: String,
    willModify: Bool,
    conflictReason: String?
  ) {
    self.harness = harness
    self.targetPath = targetPath
    self.redactedDiff = redactedDiff
    self.willModify = willModify
    self.conflictReason = conflictReason
  }
}

public struct HarnessInstallReceipt: Codable, Equatable, Sendable {
  public let harness: HarnessID
  public let targetPath: URL
  public let previousEntryJSONOrTOML: String?
  public let installedAt: Date
  public let assistantIdentity: MCPAssistantIdentity?

  public init(
    harness: HarnessID,
    targetPath: URL,
    previousEntryJSONOrTOML: String?,
    installedAt: Date = Date(),
    assistantIdentity: MCPAssistantIdentity? = nil
  ) {
    self.harness = harness
    self.targetPath = targetPath
    self.previousEntryJSONOrTOML = previousEntryJSONOrTOML
    self.installedAt = installedAt
    self.assistantIdentity = assistantIdentity
  }

  /// Keep the original non-Relay entry through catalog changes and credential replacement.
  public func preservingOriginalEntry(from previous: HarnessInstallReceipt?) -> Self {
    guard previousEntryJSONOrTOML == nil, let previous,
      previous.harness == harness, previous.targetPath == targetPath
    else { return self }
    return Self(
      harness: harness, targetPath: targetPath,
      previousEntryJSONOrTOML: previous.previousEntryJSONOrTOML,
      installedAt: installedAt, assistantIdentity: assistantIdentity)
  }
}

public struct HarnessInstallOutcome: Equatable, Sendable {
  public let plan: HarnessInstallPlan
  public let receipt: HarnessInstallReceipt?
  public let usedCLI: Bool
  public let cliProbeSummary: String?

  public init(
    plan: HarnessInstallPlan,
    receipt: HarnessInstallReceipt?,
    usedCLI: Bool,
    cliProbeSummary: String? = nil
  ) {
    self.plan = plan
    self.receipt = receipt
    self.usedCLI = usedCLI
    self.cliProbeSummary = cliProbeSummary
  }
}

public struct HarnessUndoOutcome: Equatable, Sendable {
  public let harness: HarnessID
  public let targetPath: URL
  public let modified: Bool
  public let usedCLI: Bool
  public let restoredPreviousEntry: Bool

  public init(
    harness: HarnessID,
    targetPath: URL,
    modified: Bool,
    usedCLI: Bool,
    restoredPreviousEntry: Bool
  ) {
    self.harness = harness
    self.targetPath = targetPath
    self.modified = modified
    self.usedCLI = usedCLI
    self.restoredPreviousEntry = restoredPreviousEntry
  }
}

public enum HarnessCLIProbeResult: Equatable, Sendable {
  case notApplicable
  case cliUnavailable
  case passed(String)
  case failed(String)
}

// MARK: - Errors

public enum HarnessInstallerError: Error, Equatable, Sendable, LocalizedError {
  case workspaceConfigRefused(URL)
  case unsupportedRemoteGateway(String)
  case conflictingEntry(String)
  case malformedConfiguration(String)
  case atomicWrite(AtomicConfigWriterError)
  case cliExecutionFailed(command: String, exitCode: Int32, stderr: String)
  case probeFailed(String)

  public var errorDescription: String? {
    switch self {
    case .workspaceConfigRefused(let url):
      return
        "Refusing to modify workspace configuration at \(url.path); user-scope config is required."
    case .unsupportedRemoteGateway(let reason):
      return "Remote OpenClaw Gateway is not supported for Mac-local MCP: \(reason)"
    case .conflictingEntry(let reason):
      return "Conflicting mac-relay entry detected: \(reason)"
    case .malformedConfiguration(let reason):
      return "Malformed configuration file: \(reason)"
    case .atomicWrite(let err):
      return "Atomic config write failed: \(err.localizedDescription)"
    case .cliExecutionFailed(let command, let exitCode, let stderr):
      return "CLI command '\(command)' failed with exit code \(exitCode): \(stderr)"
    case .probeFailed(let reason):
      return "MCP probe failed: \(reason)"
    }
  }
}

// MARK: - Process Runner (Argv Only, Zero Shell Interpolation)

public struct ProcessExecutionResult: Equatable, Sendable {
  public let exitCode: Int32
  public let stdout: Data
  public let stderr: Data

  public init(exitCode: Int32, stdout: Data, stderr: Data) {
    self.exitCode = exitCode
    self.stdout = stdout
    self.stderr = stderr
  }

  public var stdoutString: String {
    String(data: stdout, encoding: .utf8) ?? ""
  }

  public var stderrString: String {
    String(data: stderr, encoding: .utf8) ?? ""
  }
}

public protocol ProcessRunning: Sendable {
  func run(
    executableURL: URL,
    arguments: [String],
    environment: [String: String]?,
    stdinData: Data?
  ) async throws -> ProcessExecutionResult
}

public struct FoundationProcessRunner: ProcessRunning {
  public init() {}

  public func run(
    executableURL: URL,
    arguments: [String],
    environment: [String: String]? = nil,
    stdinData: Data? = nil
  ) async throws -> ProcessExecutionResult {
    try await withCheckedThrowingContinuation { continuation in
      let process = Process()
      process.executableURL = executableURL
      process.arguments = arguments
      if let environment {
        process.environment = environment
      }

      let stdoutPipe = Pipe()
      let stderrPipe = Pipe()
      process.standardOutput = stdoutPipe
      process.standardError = stderrPipe

      let stdinPipe = Pipe()
      process.standardInput = stdinPipe

      do {
        try process.run()
      } catch {
        continuation.resume(throwing: error)
        return
      }

      if let stdinData {
        stdinPipe.fileHandleForWriting.write(stdinData)
      }
      try? stdinPipe.fileHandleForWriting.close()

      process.terminationHandler = { finished in
        let out = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let err = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        continuation.resume(
          returning: ProcessExecutionResult(
            exitCode: finished.terminationStatus,
            stdout: out,
            stderr: err
          )
        )
      }
    }
  }
}
