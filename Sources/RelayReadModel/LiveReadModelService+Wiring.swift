import AdditionalSourcesCore
import Foundation
import IMsgCore
import IMsgRelayCore
import PhotosRelayCore
import RelayCore

extension LiveReadModelService {
  public static func makeLive(
    policyStore: any MCPPolicyProviding = MCPPolicyStore(),
    tokenCodec: MCPTokenCodec = MCPTokenCodec(),
    relayConfigProvider: @escaping @Sendable () -> RelayConfig = {
      (try? RelayConfigStore().load()) ?? RelayConfig()
    },
    additionalConfig: AdditionalSourcesConfig = AdditionalSourcesConfig(),
    photosMetadataProvider: (any PhotosMetadataProviding)? = nil,
    allowAppBookmarks: Bool = true
  ) -> LiveReadModelService {
    let config = relayConfigProvider()
    let messagesDBPath = config.messagesDBPath ?? MessageStore.defaultPath
    var scopedReaders = LiveScopedReaders.make()
    if !allowAppBookmarks { scopedReaders[.folders] = nil }
    let tcc = LiveTCCAuthorizationChecker(
      scopedReaders: scopedReaders,
      messagesDBPath: messagesDBPath,
      notesDBPath: additionalConfig.notesDatabasePath,
      voiceMemosPath: additionalConfig.voiceMemosSourcePath
    )
    let contactsDirectory = AppleContactsDirectory(defaultRegion: config.defaultRegion)
    let messagesAdapter = MessagesSourceAdapter(
      storeProvider: { try MessageStore(path: messagesDBPath) },
      configProvider: relayConfigProvider,
      contactsDirectory: contactsDirectory
    )

    #if os(macOS)
      let defaultPhotosDB =
        FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Pictures/Photos Library.photoslibrary/database/Photos.sqlite")
        .path
      let resolvedPhotosEnricher: any PhotosMetadataProviding =
        photosMetadataProvider ?? LivePhotosSQLiteEnricher(databasePath: defaultPhotosDB)
      let photosProvider: any PhotosLibraryProviding = LivePhotosLibraryProvider(
        metadataEnricher: resolvedPhotosEnricher
      )
      let contactsProvider: any ContactsSnapshotProviding = LiveAppleContactsSnapshotProvider(
        defaultRegion: config.defaultRegion
      )
    #else
      let photosProvider: any PhotosLibraryProviding = MockPhotosLibraryProvider(authState: .denied)
      let contactsProvider: any ContactsSnapshotProviding = InMemoryContactsSnapshotProvider(
        granted: false, records: []
      )
    #endif

    return LiveReadModelService(
      policyStore: policyStore,
      tccChecker: tcc,
      tokenCodec: tokenCodec,
      messages: messagesAdapter,
      photos: PhotosSourceAdapter(provider: photosProvider),
      notes: NotesSourceAdapter(databasePath: additionalConfig.notesDatabasePath),
      voiceMemos: VoiceMemosSourceAdapter(
        recordingsDirectory: URL(fileURLWithPath: additionalConfig.voiceMemosSourcePath)
      ),
      contacts: ContactsSourceAdapter(provider: contactsProvider),
      immich: LiveImmichSourceAdapter(),
      scopedReaders: scopedReaders
    )
  }
}

private struct NullPhotosMetadataProvider: PhotosMetadataProviding {
  func metadataByUUID(for uuids: [String]) async -> (
    records: [String: PhotosMetadataRecord], overallStatus: MetadataEnrichmentStatus
  ) {
    ([:], .notRequested)
  }
}
