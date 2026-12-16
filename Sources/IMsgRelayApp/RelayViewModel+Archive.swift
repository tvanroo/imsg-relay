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
  func runAdditionalSourcesNow() {
    guard !isRunningAdditionalSources else { return }
    isRunningAdditionalSources = true
    additionalSourcesResult = nil
    lastError = nil

    Task {
      defer { isRunningAdditionalSources = false }
      let staging = StagingManager()
      var parts: [String] = []
      var failures = 0
      let upgradeFailed: Bool
      do {
        try prepareInventoryUpgrade()
        try await inventoryUpgrade?.value
        upgradeFailed = false
        inventoryUpgrade = nil
      } catch {
        upgradeFailed = true
      }
      for source in [ArchiveSource.voiceMemos, .notes, .contacts] {
        for destination in multiConfig.activeDestinations(for: source) {
          let name = source.rawValue + " → " + destination.name
          do {
            if upgradeFailed {
              let snapshot = pendingInventoryBinding ?? multiConfig
              try await Task.detached(priority: .utility) {
                try SourcesInventoryStore.migrateLegacyIfNeeded(
                  config: snapshot, destinationID: destination.id)
              }.value
            }
            let detail = try await backUp(source, to: destination, staging: staging)
            parts.append(name + " · " + detail)
          } catch {
            failures += 1
            parts.append(name + " · " + error.localizedDescription)
          }
        }
      }
      additionalSourcesResult =
        parts.isEmpty ? "No active backup routes." : parts.joined(separator: "\n")
      if failures > 0 {
        lastError = "Some backups failed. Check the affected copies in Mac backups and retry."
      }
      await refreshPhotosMetricsOnly()
    }
  }

  private func backUp(
    _ source: ArchiveSource, to destCfg: DestinationConfig,
    staging: StagingManager
  ) async throws -> String {
    let inv = try SourcesInventoryStore(destinationID: destCfg.id)
    let dest = try makeDestination(from: destCfg)
    switch source {
    case .voiceMemos:
      let vm = VoiceMemosSource(
        recordingsDirectory: URL(
          fileURLWithPath: multiConfig.additionalSources.voiceMemosSourcePath, isDirectory: true
        ),
        inventoryStore: inv,
        stagingManager: staging,
        destination: dest
      )
      let r = try await vm.syncOnce()
      return "+\(r.revisionsCreated)/\(r.scanned)"
    case .notes:
      let notes = AppleNotesSource(
        noteStoreDatabasePath: multiConfig.additionalSources.notesDatabasePath,
        inventoryStore: inv,
        stagingManager: staging,
        destination: dest
      )
      let r = try await notes.syncOnce()
      return "+\(r.revisionsCreated)/\(r.scanned)"
    case .contacts:
      #if os(macOS)
        let provider = LiveAppleContactsSnapshotProvider(defaultRegion: config.defaultRegion)
      #else
        let provider = InMemoryContactsSnapshotProvider(records: [])
      #endif
      let cs = ContactsSnapshotSource(
        provider: provider,
        inventoryStore: inv,
        stagingManager: staging,
        destination: dest
      )
      let r = try await cs.snapshotNow()
      return "\(r.contactCount) (\(r.createdNewRevision ? "new rev" : "unchanged"))"
    case .photos: throw DestinationError.invalidConfiguration("Use the Photos backup controls.")
    }
  }

  func selectedPrimaryDestinationConfig() -> DestinationConfig? {
    multiConfig.activeDestinations(for: .photos).first
  }

  func makeDestination(
    from cfg: DestinationConfig,
    transientImmichAPIKey: String? = nil,
    transientS3AccessKey: String? = nil,
    transientS3SecretKey: String? = nil,
    transientResticPassword: String? = nil
  ) throws -> any ArchiveDestination {
    switch cfg.kind {
    case .immich:
      guard !cfg.immichEndpoints.isEmpty else {
        throw DestinationError.invalidConfiguration(
          "Immich destination '\(cfg.name)' requires at least one server URL.")
      }
      let cleanKey = transientImmichAPIKey?.trimmingCharacters(in: .whitespacesAndNewlines)
      let creds: any ImmichCredentialProviding =
        if let cleanKey, !cleanKey.isEmpty {
          StaticImmichCredentialProvider(cleanKey)
        } else {
          KeychainImmichCredentialProvider()
        }
      return ImmichDestination(
        id: cfg.id,
        name: cfg.name,
        endpoints: cfg.immichEndpoints,
        features: ImmichSyncFeatureFlags(
          deviceID: cfg.immichDeviceID,
          syncAlbums: cfg.immichSyncAlbums,
          syncStacks: cfg.immichSyncStacks,
          syncTags: cfg.immichSyncTags,
          syncPeopleAndFaces: cfg.immichSyncPeopleAndFaces
        ),
        keychainAccount: cfg.keychainAccount,
        credentialProvider: creds,
        transport: URLSessionHTTPTransport(allowSelfSignedTLS: cfg.immichAllowSelfSignedTLS),
        preferredLibrary: multiConfig.routePolicy.preferredLibrary(for: cfg.id),
        syncFavorites: cfg.immichTwoWayFavorites
          && multiConfig.routePolicy.permits(from: .storage(cfg.id), to: .photos),
        syncDatesAndLocations: cfg.immichTwoWayDatesAndLocations
          && multiConfig.routePolicy.permits(from: .storage(cfg.id), to: .photos)
      )
    case .smbNAS:
      let hasEndpoints = !cfg.shareEndpoints.isEmpty
      guard hasEndpoints || !cfg.rootPath.isEmpty else {
        throw DestinationError.invalidConfiguration(
          "Destination '\(cfg.name)' requires a root path or at least one failover endpoint.")
      }
      let fallbackPath =
        cfg.rootPath.isEmpty
        ? RelayCorePaths.managedMountsDirectory.appendingPathComponent(cfg.id, isDirectory: true)
          .path
        : cfg.rootPath
      return AtomicFilesystemDestination(
        id: cfg.id,
        name: cfg.name,
        kind: .smbNAS,
        rootURL: URL(fileURLWithPath: fallbackPath, isDirectory: true),
        shareEndpoints: cfg.shareEndpoints,
        archiveSubpath: cfg.archiveSubpath,
        autoMountEnabled: cfg.autoMountEnabled,
        requireNetworkFilesystem: cfg.requireNetworkFilesystem || hasEndpoints,
        expectedVolumeUUID: cfg.expectedVolumeUUID,
        mountManager: NetworkMountManager.shared
      )
    case .localVolume:
      guard !cfg.rootPath.isEmpty else {
        throw DestinationError.invalidConfiguration("Destination '\(cfg.name)' has empty path.")
      }
      return LocalVolumeDestination(
        id: cfg.id,
        name: cfg.name,
        rootURL: URL(fileURLWithPath: cfg.rootPath, isDirectory: true),
        expectedVolumeUUID: cfg.expectedVolumeUUID ?? ""
      )
    case .s3Compatible:
      let cleanAK = transientS3AccessKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let cleanSK = transientS3SecretKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let s3Creds: any S3CredentialProviding =
        (!cleanAK.isEmpty && !cleanSK.isEmpty)
        ? StaticS3CredentialProvider(
          S3Credentials(accessKeyID: cleanAK, secretAccessKey: cleanSK))
        : KeychainS3CredentialProvider()
      return S3CompatibleDestination(
        id: cfg.id,
        name: cfg.name,
        endpoint: cfg.s3Endpoint,
        bucket: cfg.s3Bucket,
        region: cfg.s3Region,
        prefix: cfg.s3Prefix,
        forcePathStyle: cfg.s3ForcePathStyle,
        keychainAccount: cfg.keychainAccount,
        credentialProvider: s3Creds
      )
    case .restic:
      let cleanPW = transientResticPassword?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let resticCreds: any ResticPasswordProviding =
        !cleanPW.isEmpty
        ? StaticResticPasswordProvider(cleanPW) : KeychainResticPasswordProvider()
      return ResticDestination(
        id: cfg.id,
        name: cfg.name,
        repository: cfg.resticRepo,
        binaryPath: cfg.resticBinaryPath,
        keychainAccount: cfg.keychainAccount,
        passwordProvider: resticCreds
      )
    }
  }
}
