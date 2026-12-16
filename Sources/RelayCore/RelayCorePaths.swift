import Foundation

public enum RelayCorePaths {
  // MARK: - Primary Mac Relay Locations

  public static var configDirectory: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(".config", isDirectory: true)
      .appendingPathComponent("mac-relay", isDirectory: true)
  }

  public static var configFile: URL {
    configDirectory.appendingPathComponent("config.json")
  }

  public static var appSupportDirectory: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library", isDirectory: true)
      .appendingPathComponent("Application Support", isDirectory: true)
      .appendingPathComponent("mac-relay", isDirectory: true)
  }

  public static var journalDatabase: URL {
    appSupportDirectory.appendingPathComponent("journal.sqlite")
  }

  public static var photosDatabase: URL {
    appSupportDirectory.appendingPathComponent("photos-state.sqlite")
  }

  public static var additionalSourcesDatabase: URL {
    appSupportDirectory.appendingPathComponent("sources-state.sqlite")
  }

  public static var mcpPolicyFile: URL {
    appSupportDirectory.appendingPathComponent("mcp-policy.json")
  }

  public static var mcpLocalSocket: URL {
    appSupportDirectory.appendingPathComponent("mcp.sock")
  }

  public static var cloudStateFile: URL {
    appSupportDirectory.appendingPathComponent("cloud-state.json")
  }

  public static var onboardingCompletedMarker: URL {
    appSupportDirectory.appendingPathComponent("onboarding-complete")
  }

  public static var logsDirectory: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library", isDirectory: true)
      .appendingPathComponent("Logs", isDirectory: true)
      .appendingPathComponent("mac-relay", isDirectory: true)
  }

  public static var stagingDirectory: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library", isDirectory: true)
      .appendingPathComponent("Caches", isDirectory: true)
      .appendingPathComponent("mac-relay", isDirectory: true)
      .appendingPathComponent("staging", isDirectory: true)
  }

  public static var managedMountsDirectory: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library", isDirectory: true)
      .appendingPathComponent("Caches", isDirectory: true)
      .appendingPathComponent("mac-relay", isDirectory: true)
      .appendingPathComponent("mounts", isDirectory: true)
  }

  public static var launchAgentPlist: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library", isDirectory: true)
      .appendingPathComponent("LaunchAgents", isDirectory: true)
      .appendingPathComponent("com.mac-relay.agent.plist")
  }

  public static let appBundleIdentifier = "com.mac-relay.app"
  public static let launchAgentLabel = "com.mac-relay.agent"
  public static let destinationsKeychainService = "com.mac-relay.destinations"
  public static let cloudKeychainService = "com.mac-relay.cloud"

  // MARK: - Legacy iMsg Relay Locations (Preserved Non-Destructively)

  public static var legacyConfigFile: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(".config", isDirectory: true)
      .appendingPathComponent("imsg-relay", isDirectory: true)
      .appendingPathComponent("config.json")
  }

  public static var legacyAppSupportDirectory: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library", isDirectory: true)
      .appendingPathComponent("Application Support", isDirectory: true)
      .appendingPathComponent("imsg-relay", isDirectory: true)
  }

  public static var legacyStateDatabase: URL {
    legacyAppSupportDirectory.appendingPathComponent("state.sqlite")
  }

  public static var legacyLaunchAgentPlist: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library", isDirectory: true)
      .appendingPathComponent("LaunchAgents", isDirectory: true)
      .appendingPathComponent("com.imsg-relay.agent.plist")
  }

  public static let legacyOAuthKeychainService = "com.imsg-relay.google-oauth"
  public static let legacyBundleIdentifier = "com.imsg-relay.app"
}
