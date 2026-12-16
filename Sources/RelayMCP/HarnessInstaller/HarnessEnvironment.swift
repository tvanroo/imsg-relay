import Foundation

public struct HarnessEnvironment: Sendable {
  public static let defaultRelayExecutablePath = "/Applications/Mac Relay.app/Contents/MacOS/imsg"

  public let homeDirectory: URL
  public let applicationsDirectory: URL
  public let relayExecutableURL: URL
  public let pathOverrides: [HarnessID: URL]
  public let cliExecutableOverrides: [String: URL]
  public let cliSearchPaths: [URL]
  public let allowForeignOwnershipForTesting: Bool

  public init(
    homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
    applicationsDirectory: URL = URL(fileURLWithPath: "/Applications", isDirectory: true),
    relayExecutableURL: URL = URL(fileURLWithPath: defaultRelayExecutablePath),
    pathOverrides: [HarnessID: URL] = [:],
    cliExecutableOverrides: [String: URL] = [:],
    cliSearchPaths: [URL] = HarnessEnvironment.defaultCLISearchPaths,
    allowForeignOwnershipForTesting: Bool = false
  ) {
    self.homeDirectory = homeDirectory
    self.applicationsDirectory = applicationsDirectory
    self.relayExecutableURL = relayExecutableURL
    self.pathOverrides = pathOverrides
    self.cliExecutableOverrides = cliExecutableOverrides
    self.cliSearchPaths = cliSearchPaths
    self.allowForeignOwnershipForTesting = allowForeignOwnershipForTesting
  }

  public static var defaultCLISearchPaths: [URL] {
    let raw = ProcessInfo.processInfo.environment["PATH"] ?? ""
    var urls = raw.split(separator: ":").map { URL(fileURLWithPath: String($0), isDirectory: true) }
    let standard = [
      "/opt/homebrew/bin",
      "/usr/local/bin",
      "/usr/bin",
    ].map { URL(fileURLWithPath: $0, isDirectory: true) }
    for url in standard where !urls.contains(url) {
      urls.append(url)
    }
    return urls
  }

  public func resolveTargetPath(for harness: HarnessID) throws -> URL {
    let resolved: URL
    if let override = pathOverrides[harness] {
      resolved = override
    } else if harness == .codexCLI,
      homeDirectory.standardizedFileURL
        == FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL,
      let codexHome = ProcessInfo.processInfo.environment["CODEX_HOME"],
      !codexHome.isEmpty
    {
      resolved = URL(fileURLWithPath: codexHome, isDirectory: true).appendingPathComponent(
        "config.toml")
    } else if harness == .openClaw {
      resolved = resolveOpenClawConfigPath()
    } else {
      resolved = homeDirectory.appendingPathComponent(harness.candidateConfigRelativePath)
    }

    try validateUserScopeTarget(resolved, for: harness)
    return resolved
  }

  public func validateUserScopeTarget(_ url: URL, for harness: HarnessID) throws {
    if harness == .vsCodeCopilot {
      let components = url.standardizedFileURL.pathComponents
      if components.contains(".vscode") {
        throw HarnessInstallerError.workspaceConfigRefused(url)
      }
    }
  }

  public func resolveCLIExecutable(for harness: HarnessID) -> URL? {
    guard let command = harness.cliCommandName else { return nil }
    if let override = cliExecutableOverrides[command] {
      return override
    }
    let fm = FileManager.default
    let userLocalCandidates = [
      homeDirectory.appendingPathComponent(".local/bin/\(command)"),
      homeDirectory.appendingPathComponent(".npm-global/bin/\(command)"),
      homeDirectory.appendingPathComponent(".antigravity/antigravity/bin/\(command)"),
    ]
    for candidate in userLocalCandidates where fm.isExecutableFile(atPath: candidate.path) {
      return candidate
    }
    for dir in cliSearchPaths {
      let candidate = dir.appendingPathComponent(command)
      if fm.isExecutableFile(atPath: candidate.path) {
        return candidate
      }
    }
    return nil
  }

  public func isAppInstalled(for harness: HarnessID) -> Bool {
    let fm = FileManager.default
    for name in harness.appBundleNames {
      let systemApp = applicationsDirectory.appendingPathComponent(name, isDirectory: true)
      let userApp =
        homeDirectory
        .appendingPathComponent("Applications", isDirectory: true)
        .appendingPathComponent(name, isDirectory: true)
      if fm.fileExists(atPath: systemApp.path) || fm.fileExists(atPath: userApp.path) {
        return true
      }
    }
    return false
  }

  public func hasParentRoot(for targetURL: URL, harness: HarnessID) -> Bool {
    let fm = FileManager.default
    if fm.fileExists(atPath: targetURL.path) {
      return true
    }
    if pathOverrides[harness] != nil {
      return true
    }
    let parent = targetURL.deletingLastPathComponent()
    if harness == .claudeCode {
      let claudeDir = homeDirectory.appendingPathComponent(".claude", isDirectory: true)
      return fm.fileExists(atPath: claudeDir.path)
    }
    if harness == .antigravity {
      let geminiConfig = homeDirectory.appendingPathComponent(".gemini/config", isDirectory: true)
      return fm.fileExists(atPath: geminiConfig.path)
    }
    if harness == .geminiCLI {
      let geminiDir = homeDirectory.appendingPathComponent(".gemini", isDirectory: true)
      return fm.fileExists(atPath: geminiDir.path)
    }
    return fm.fileExists(atPath: parent.path)
  }

  private func resolveOpenClawConfigPath() -> URL {
    let fm = FileManager.default
    let candidates = [
      homeDirectory.appendingPathComponent(".openclaw/openclaw.json"),
      homeDirectory.appendingPathComponent(".openclaw/config.json"),
      homeDirectory.appendingPathComponent(".config/openclaw/config.json"),
    ]
    for candidate in candidates where fm.fileExists(atPath: candidate.path) {
      return candidate
    }
    return candidates[0]
  }
}
