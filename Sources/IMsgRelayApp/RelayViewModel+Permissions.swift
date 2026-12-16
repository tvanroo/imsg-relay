import AdditionalSourcesCore
import Foundation
import IMsgCore
import IMsgRelayCore
import PhotosRelayCore
import RelayCore
import SwiftUI

#if os(macOS)
  import AppKit
  import Photos
#endif

extension RelayViewModel {
  // Rechecks must be passive. Only the selected permission button may request access.
  func recheckPermissions() async {
    guard !isBootstrappingPermissions else { return }
    isBootstrappingPermissions = true
    defer { isBootstrappingPermissions = false }
    await runPersistentHealthTick()
  }

  func requestLocalNetworkPermission() {
    Task {
      #if os(macOS)
        NSApp.activate(ignoringOtherApps: true)
      #endif
      let state = await LocalNetworkPermissionChecker.checkAndPrompt(timeoutSeconds: 5.0)
      localNetworkStatus = state
      if state == .denied {
        lastError =
          "Local Network access was denied. Enable Mac Relay in System Settings -> Privacy & Security -> Local Network."
      } else if state == .granted {
        lastError = nil
        appendUnifiedEvent(
          PipelineEvent(
            pipelineID: "permissions", level: .info,
            summary: "Local Network (LAN) access granted"))
      }
    }
  }

  func openLocalNetworkSettings() {
    #if os(macOS)
      if let url = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")
      {
        NSWorkspace.shared.open(url)
      }
    #endif
  }

  // MARK: - LaunchAgent, URLs, Permissions

  func setLaunchAtLogin(_ enabled: Bool) {
    do {
      if enabled {
        let appPath = Bundle.main.executablePath ?? CommandLine.arguments.first ?? ""
        try launchAgent.install(programArguments: [appPath])
      } else {
        try launchAgent.uninstall()
      }
      launchAgentInstalled = launchAgent.isInstalled()
      config.launchAtLogin = launchAgentInstalled
      saveConfig()
    } catch {
      lastError = error.localizedDescription
    }
  }

  func openLogsFolder() {
    #if os(macOS)
      try? FileManager.default.createDirectory(
        at: RelayCorePaths.logsDirectory, withIntermediateDirectories: true)
      NSWorkspace.shared.open(RelayCorePaths.logsDirectory)
    #endif
  }

  func openConfigFile() {
    #if os(macOS)
      if !FileManager.default.fileExists(atPath: RelayPaths.configFile.path) {
        saveConfig()
      }
      NSWorkspace.shared.activateFileViewerSelecting([RelayPaths.configFile])
    #endif
  }

  func openMultiConfigFile() {
    #if os(macOS)
      if !FileManager.default.fileExists(atPath: RelayCorePaths.configFile.path) {
        saveMultiConfig()
      }
      NSWorkspace.shared.activateFileViewerSelecting([RelayCorePaths.configFile])
    #endif
  }

  func openStateFolder() {
    #if os(macOS)
      try? FileManager.default.createDirectory(
        at: RelayCorePaths.appSupportDirectory, withIntermediateDirectories: true)
      NSWorkspace.shared.open(RelayCorePaths.appSupportDirectory)
    #endif
  }

  func openGitHubRepo() {
    #if os(macOS)
      if let url = URL(string: "https://github.com/tvanroo/imsg-relay") {
        NSWorkspace.shared.open(url)
      }
    #endif
  }

  func requestContactsPermission() {
    Task {
      #if os(macOS)
        NSApp.activate(ignoringOtherApps: true)
        let granted = await AppleContactsDirectory.requestAccessIfNeeded()
        contactsAuthorized = granted
        if granted {
          contactsDirectory.reload()
          indexedContactHandles = contactsDirectory.indexedHandleCount
          appendEvent(.info, "Apple Contacts authorized (\(indexedContactHandles) handles indexed)")
        } else {
          lastError =
            "Apple Contacts access denied. Enable Mac Relay in System Settings -> Privacy & Security -> Contacts."
        }
      #endif
    }
  }

  func requestPhotosPermission() {
    Task {
      #if os(macOS)
        NSApp.activate(ignoringOtherApps: true)
        let enricher = LivePhotosSQLiteEnricher(
          databasePath: multiConfig.photos.resolvedPhotosDatabasePath)
        let lib = LivePhotosLibraryProvider(metadataEnricher: enricher)
        let state = await lib.requestAuthorizationIfNeeded()
        photosAuthorization = state
        if state.canReadAssets {
          lastError = nil
          appendUnifiedEvent(
            PipelineEvent(
              pipelineID: "photos_archive", level: .info,
              summary: "Apple Photos access authorized (\(state.rawValue))"))
          if let pipe = await rebuildPhotosPipelineIfConfigured() {
            await supervisor?.register(pipe)
            startPhotosObserverIfAuthorized(pipeline: pipe)
          }
        } else {
          lastError =
            "Apple Photos access is \(state.rawValue). Enable Mac Relay in System Settings -> Privacy & Security -> Photos."
        }
      #endif
    }
  }

  func revealAppInFinder() {
    #if os(macOS)
      NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    #endif
  }

  func relaunchApp() {
    #if os(macOS)
      let bundleURL = Bundle.main.bundleURL
      Task {
        markCleanShutdownSync()
        await stopAllPipelines()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-n", bundleURL.path]
        try? proc.run()
        NSApplication.shared.terminate(nil)
      }
    #endif
  }

  func refreshStatus() async {
    isSignedIn = await oauth.isSignedIn() && configReadable
    hasStoredClientSecret = await oauth.hasClientSecret()
    launchAgentInstalled = launchAgent.isInstalled()
    let dbPath = config.messagesDBPath ?? MessageStore.defaultPath
    fullDiskAccessGranted = (try? MessageStore(path: dbPath)) != nil
    contactsAuthorized = AppleContactsDirectory.isAuthorized
    if contactsAuthorized {
      contactsDirectory.reload()
      indexedContactHandles = contactsDirectory.indexedHandleCount
    }
    #if os(macOS)
      let enricher = LivePhotosSQLiteEnricher(
        databasePath: multiConfig.photos.resolvedPhotosDatabasePath)
      photosAuthorization = await LivePhotosLibraryProvider(metadataEnricher: enricher)
        .authorizationStatus()
    #endif
    await refreshStatsOnly()
    await refreshPhotosMetricsOnly()
  }

  func openFullDiskAccessSettings() {
    #if os(macOS)
      if let url = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")
      {
        NSWorkspace.shared.open(url)
      }
    #endif
  }

  func openContactsSettings() {
    #if os(macOS)
      if let url = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Contacts")
      {
        NSWorkspace.shared.open(url)
      }
    #endif
  }

  func openPhotosSettings() {
    #if os(macOS)
      if let url = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos")
      {
        NSWorkspace.shared.open(url)
      }
    #endif
  }
}
