import Foundation
import RelayCore

#if os(macOS)
  import ServiceManagement
#endif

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
    func runLaunchctl(_ args: [String]) throws -> Int32 {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
      process.arguments = args
      process.standardOutput = FileHandle.nullDevice
      process.standardError = FileHandle.nullDevice
      try process.run()
      process.waitUntilExit()
      return process.terminationStatus
    }
  #endif
}

#if os(macOS)
  extension LaunchAgentManager {
    public enum Registration: Equatable, Sendable {
      case off, enabled, requiresApproval, unverified
    }

    public static func shouldRegisterOnLaunch(
      enabled: Bool, alreadyHandled: Bool, hasAgent: Bool, status: SMAppService.Status,
      bundleID: String?, bundleURL: URL, home: URL
    ) -> Bool {
      // A clean installation can report notFound until the first registration.
      enabled && !alreadyHandled && !hasAgent && (status == .notRegistered || status == .notFound)
        && isInstalledApp(bundleID: bundleID, bundleURL: bundleURL, home: home)
    }

    public static func isInstalledApp(bundleID: String?, bundleURL: URL, home: URL) -> Bool {
      guard bundleID == RelayCorePaths.appBundleIdentifier, bundleURL.pathExtension == "app"
      else { return false }
      let parent = bundleURL.resolvingSymlinksInPath().deletingLastPathComponent().path
      return parent == "/Applications" || parent == home.appendingPathComponent("Applications").path
    }

    public func appRegistration() -> Registration {
      switch SMAppService.mainApp.status {
      case .enabled: return .enabled
      case .requiresApproval: return .requiresApproval
      default: return registration()
      }
    }

    /// Query the user's choice for our own launch agent without changing registration.
    public func registration() -> Registration {
      Self.registration(
        plist: plistFileURL, legacy: RelayCorePaths.legacyLaunchAgentPlist,
        exists: { FileManager.default.fileExists(atPath: $0.path) },
        status: { SMAppService.statusForLegacyPlist(at: $0) })
    }

    static func registration(
      plist: URL, legacy: URL, exists: (URL) -> Bool, status: (URL) -> SMAppService.Status
    ) -> Registration {
      let currentExists = exists(plist)
      let legacyExists = exists(legacy)
      guard currentExists || legacyExists else { return .off }
      // Two files may point at different app builds. Avoid a false confirmation.
      guard currentExists != legacyExists else { return .unverified }
      switch status(currentExists ? plist : legacy) {
      case .enabled: return .enabled
      case .requiresApproval: return .requiresApproval
      case .notRegistered, .notFound: return .unverified
      @unknown default: return .unverified
      }
    }
  }
#endif
