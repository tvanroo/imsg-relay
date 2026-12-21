#if os(macOS)
  import Foundation
  import RelayCore
  import ServiceManagement

  extension LaunchAgentManager {
    /// Only retire the app launcher we shipped. The CLI and custom jobs can share its label.
    static func ownsLegacyLauncher(_ url: URL, home: URL) throws -> Bool {
      let values = try url.resourceValues(forKeys: [
        .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
      ])
      guard values.isRegularFile == true, values.isSymbolicLink == false,
        let size = values.fileSize, size <= 65536,
        let job = try PropertyListSerialization.propertyList(
          from: Data(contentsOf: url), format: nil) as? [String: Any],
        job["Label"] as? String == legacyLabel,
        job["RunAtLoad"] as? Bool == true, job["Disabled"] as? Bool != true,
        Set(job.keys).isSubset(of: [
          "Label", "ProgramArguments", "RunAtLoad", "KeepAlive", "ProcessType",
          "StandardOutPath", "StandardErrorPath", "Disabled",
        ]),
        let args = job["ProgramArguments"] as? [String], args.count == 1
      else { return false }
      let path = "/Applications/iMsg Relay.app/Contents/MacOS/IMsgRelayApp"
      return args[0] == path || args[0] == home.path + path
    }

    static func migrateLegacy(
      legacy: URL, home: URL, archive: URL, oldStatus: SMAppService.Status,
      status: () -> SMAppService.Status, register: () throws -> Void,
      unload: () throws -> Void
    ) throws {
      guard oldStatus == .enabled, try ownsLegacyLauncher(legacy, home: home) else { return }
      let initial = status()
      if initial == .notRegistered || initial == .notFound { try register() }
      // Leave the original intact if registration failed or still needs user approval.
      guard status() == .enabled else { return }
      let files = FileManager.default
      try files.createDirectory(
        at: archive.deletingLastPathComponent(), withIntermediateDirectories: true)
      try files.moveItem(at: legacy, to: archive)
      do {
        try unload()
      } catch {
        try files.moveItem(at: archive, to: legacy)
        throw error
      }
    }

    public func migrateLegacyAppIfNeeded() throws {
      let old = RelayCorePaths.legacyLaunchAgentPlist
      guard !FileManager.default.fileExists(atPath: plistFileURL.path),
        FileManager.default.fileExists(atPath: old.path)
      else { return }
      let backup = RelayCorePaths.legacyAppSupportDirectory
        .appendingPathComponent("Login Items").appendingPathComponent(UUID().uuidString + ".plist")
      let service = SMAppService.mainApp
      try Self.migrateLegacy(
        legacy: old, home: FileManager.default.homeDirectoryForCurrentUser, archive: backup,
        oldStatus: SMAppService.statusForLegacyPlist(at: old),
        status: { service.status }, register: { try service.register() },
        unload: {
          let target = "gui/\(getuid())/\(Self.legacyLabel)"
          if try runLaunchctl(["print", target]) == 0,
            try runLaunchctl(["bootout", target]) != 0,
            try runLaunchctl(["print", target]) == 0
          {
            throw CocoaError(.fileWriteUnknown)
          }
        })
    }
  }
#endif
