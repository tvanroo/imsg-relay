import Foundation
import RelayCore

public struct LaunchAgentManager: Sendable {
  public static let legacyLabel = "com.imsg-relay.agent"
  public static let label = RelayCorePaths.launchAgentLabel

  public let agentLabel: String
  public let plistFileURL: URL
  public let logsDirURL: URL

  public init(
    agentLabel: String = LaunchAgentManager.label,
    plistFileURL: URL = RelayCorePaths.launchAgentPlist,
    logsDirURL: URL = RelayCorePaths.logsDirectory
  ) {
    self.agentLabel = agentLabel
    self.plistFileURL = plistFileURL
    self.logsDirURL = logsDirURL
  }

  public var plistURL: URL {
    plistFileURL
  }

  public func isInstalled() -> Bool {
    FileManager.default.fileExists(atPath: plistFileURL.path)
      || FileManager.default.fileExists(atPath: RelayCorePaths.legacyLaunchAgentPlist.path)
  }

  public func install(programArguments: [String]) throws {
    let dir = plistFileURL.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: logsDirURL, withIntermediateDirectories: true)

    // Unload legacy iMsg Relay LaunchAgent if transitioning to com.mac-relay.agent
    if plistFileURL.path != RelayCorePaths.legacyLaunchAgentPlist.path
      && FileManager.default.fileExists(atPath: RelayCorePaths.legacyLaunchAgentPlist.path)
    {
      #if os(macOS)
        _ = try? runLaunchctl([
          "bootout", "gui/\(getuid())", RelayCorePaths.legacyLaunchAgentPlist.path,
        ])
      #endif
      try? FileManager.default.removeItem(at: RelayCorePaths.legacyLaunchAgentPlist)
    }

    let stdoutPath = logsDirURL.appendingPathComponent("relay.stdout.log").path
    let stderrPath = logsDirURL.appendingPathComponent("relay.stderr.log").path

    let plist: [String: Any] = [
      "Label": agentLabel,
      "ProgramArguments": programArguments,
      "RunAtLoad": true,
      "KeepAlive": [
        "SuccessfulExit": false
      ],
      "StandardOutPath": stdoutPath,
      "StandardErrorPath": stderrPath,
      "ProcessType": "Background",
    ]

    let data = try PropertyListSerialization.data(
      fromPropertyList: plist, format: .xml, options: 0)
    try data.write(to: plistFileURL, options: .atomic)

    #if os(macOS)
      _ = try? runLaunchctl(["bootout", "gui/\(getuid())", plistFileURL.path])
      _ = try? runLaunchctl(["bootstrap", "gui/\(getuid())", plistFileURL.path])
    #endif
  }

  public func uninstall() throws {
    #if os(macOS)
      _ = try? runLaunchctl(["bootout", "gui/\(getuid())", plistFileURL.path])
      if FileManager.default.fileExists(atPath: RelayCorePaths.legacyLaunchAgentPlist.path) {
        _ = try? runLaunchctl([
          "bootout", "gui/\(getuid())", RelayCorePaths.legacyLaunchAgentPlist.path,
        ])
      }
    #endif
    if FileManager.default.fileExists(atPath: plistFileURL.path) {
      try FileManager.default.removeItem(at: plistFileURL)
    }
    if FileManager.default.fileExists(atPath: RelayCorePaths.legacyLaunchAgentPlist.path) {
      try? FileManager.default.removeItem(at: RelayCorePaths.legacyLaunchAgentPlist)
    }
  }

  #if os(macOS)
    @discardableResult
    private func runLaunchctl(_ args: [String]) throws -> Int32 {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
      process.arguments = args
      process.standardOutput = Pipe()
      process.standardError = Pipe()
      try process.run()
      process.waitUntilExit()
      return process.terminationStatus
    }
  #endif
}
