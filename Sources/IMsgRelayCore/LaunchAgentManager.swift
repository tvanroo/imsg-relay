import Foundation

public struct LaunchAgentManager: Sendable {
  public static let label = "com.imsg-relay.agent"

  public init() {}

  public var plistURL: URL {
    RelayPaths.launchAgentPlist
  }

  public func isInstalled() -> Bool {
    FileManager.default.fileExists(atPath: plistURL.path)
  }

  public func install(programArguments: [String]) throws {
    let dir = plistURL.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(
      at: RelayPaths.logsDirectory, withIntermediateDirectories: true)

    let stdoutPath = RelayPaths.logsDirectory.appendingPathComponent("relay.stdout.log").path
    let stderrPath = RelayPaths.logsDirectory.appendingPathComponent("relay.stderr.log").path

    let plist: [String: Any] = [
      "Label": Self.label,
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
    try data.write(to: plistURL, options: .atomic)

    #if os(macOS)
      _ = try? runLaunchctl(["bootout", "gui/\(getuid())", plistURL.path])
      _ = try? runLaunchctl(["bootstrap", "gui/\(getuid())", plistURL.path])
    #endif
  }

  public func uninstall() throws {
    #if os(macOS)
      _ = try? runLaunchctl(["bootout", "gui/\(getuid())", plistURL.path])
    #endif
    if FileManager.default.fileExists(atPath: plistURL.path) {
      try FileManager.default.removeItem(at: plistURL)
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
