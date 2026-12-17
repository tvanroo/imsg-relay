import CoreLocation
import Foundation
import RelayCore

#if os(macOS)
  import Photos
#endif

public struct ImmichTwoWaySyncOptions: Codable, Sendable, Equatable {
  public var preferredLibrary: PreferredLibrary?
  public var importNewAssets: Bool
  public var syncFavorites: Bool
  public var syncAlbums: Bool
  public var syncDatesAndLocations: Bool

  public init(
    importNewAssets: Bool = false,
    syncFavorites: Bool = false,
    syncAlbums: Bool = false,
    syncDatesAndLocations: Bool = false
  ) {
    self.importNewAssets = importNewAssets
    self.syncFavorites = syncFavorites
    self.syncAlbums = syncAlbums
    self.syncDatesAndLocations = syncDatesAndLocations
  }

  public init(from config: DestinationConfig, preferredLibrary: PreferredLibrary = .immich) {
    self.preferredLibrary = preferredLibrary
    self.importNewAssets = config.immichTwoWayImportNewAssets
    self.syncFavorites = config.immichTwoWayFavorites
    self.syncAlbums = config.immichTwoWayAlbums
    self.syncDatesAndLocations = config.immichTwoWayDatesAndLocations
  }

  public var anyEnabled: Bool {
    importNewAssets || syncFavorites || syncAlbums || syncDatesAndLocations
  }
}

public struct TwoWaySyncReport: Codable, Sendable, Equatable {
  public var importedAssets: Int
  public var favoritesSyncedToApple: Int
  public var datesOrLocationsSyncedToApple: Int
  public var albumsSyncedToApple: Int
  public var skippedAlreadyIndexed: Int
  public var errors: [String]

  public init(
    importedAssets: Int = 0,
    favoritesSyncedToApple: Int = 0,
    datesOrLocationsSyncedToApple: Int = 0,
    albumsSyncedToApple: Int = 0,
    skippedAlreadyIndexed: Int = 0,
    errors: [String] = []
  ) {
    self.importedAssets = importedAssets
    self.favoritesSyncedToApple = favoritesSyncedToApple
    self.datesOrLocationsSyncedToApple = datesOrLocationsSyncedToApple
    self.albumsSyncedToApple = albumsSyncedToApple
    self.skippedAlreadyIndexed = skippedAlreadyIndexed
    self.errors = errors
  }
}

public protocol PhotosLibraryWriting: Sendable {
  func importMediaFile(
    _ fileURL: URL,
    isVideo: Bool,
    creationDate: Date?,
    latitude: Double?,
    longitude: Double?,
    isFavorite: Bool,
    albumNames: [String]
  ) async throws -> String

  func updateAssetMetadata(
    localIdentifier: String,
    isFavorite: Bool?,
    creationDate: Date?,
    latitude: Double?,
    longitude: Double?
  ) async throws

  func addAsset(localIdentifier: String, toAlbumNamed albumName: String) async throws
}

#if os(macOS)
  public final class LivePhotosLibraryWriter: PhotosLibraryWriting, @unchecked Sendable {
    public init() {}

    public func importMediaFile(
      _ fileURL: URL,
      isVideo: Bool,
      creationDate: Date?,
      latitude: Double?,
      longitude: Double?,
      isFavorite: Bool,
      albumNames: [String]
    ) async throws -> String {
      var createdLocalID: String?
      try await PHPhotoLibrary.shared().performChanges {
        let req: PHAssetChangeRequest
        if isVideo {
          guard let r = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
          else { return }
          req = r
        } else {
          guard let r = PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: fileURL)
          else { return }
          req = r
        }
        if let creationDate { req.creationDate = creationDate }
        if let lat = latitude, let lon = longitude {
          req.location = CLLocation(latitude: lat, longitude: lon)
        }
        req.isFavorite = isFavorite
        if let placeholder = req.placeholderForCreatedAsset {
          createdLocalID = placeholder.localIdentifier
          for albumName in albumNames where !albumName.isEmpty {
            let col = Self.findOrCreateAlbum(named: albumName)
            col?.addAssets([placeholder] as NSFastEnumeration)
          }
        }
      }
      guard let localID = createdLocalID else {
        throw PhotosExtractionError.exportFailed(
          "PHPhotoLibrary failed to create asset for \(fileURL.lastPathComponent)")
      }
      return localID
    }

    public func updateAssetMetadata(
      localIdentifier: String,
      isFavorite: Bool?,
      creationDate: Date?,
      latitude: Double?,
      longitude: Double?
    ) async throws {
      let fetch = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
      guard let asset = fetch.firstObject else { return }
      try await PHPhotoLibrary.shared().performChanges {
        let req = PHAssetChangeRequest(for: asset)
        if let isFavorite { req.isFavorite = isFavorite }
        if let creationDate { req.creationDate = creationDate }
        if let lat = latitude, let lon = longitude {
          req.location = CLLocation(latitude: lat, longitude: lon)
        }
      }
    }

    public func addAsset(localIdentifier: String, toAlbumNamed albumName: String) async throws {
      let fetch = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
      guard let asset = fetch.firstObject else { return }
      try await PHPhotoLibrary.shared().performChanges {
        let col = Self.findOrCreateAlbum(named: albumName)
        col?.addAssets([asset] as NSFastEnumeration)
      }
    }

    private static func findOrCreateAlbum(named title: String) -> PHAssetCollectionChangeRequest? {
      let cols = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
      var found: PHAssetCollection?
      cols.enumerateObjects { col, _, stop in
        if col.localizedTitle == title {
          found = col
          stop.pointee = true
        }
      }
      if let found {
        return PHAssetCollectionChangeRequest(for: found)
      }
      return PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
    }
  }
#endif

/// Safe, opt-in two-way reconciler between an Immich server and Apple Photos.
/// Strictly non-destructive: never deletes photos from either Apple Photos or Immich,
/// and tracks every imported SHA-1 / Immich ID so assets never ping-pong.
public actor ImmichTwoWaySyncEngine {
  private let destination: ImmichDestination
  private let library: any PhotosLibraryProviding
  private let writer: any PhotosLibraryWriting
  private let inventoryStore: PhotosInventoryStore
  private let stagingManager: StagingManager
  private let options: ImmichTwoWaySyncOptions

  public init(
    destination: ImmichDestination,
    library: any PhotosLibraryProviding,
    writer: any PhotosLibraryWriting,
    inventoryStore: PhotosInventoryStore,
    stagingManager: StagingManager,
    options: ImmichTwoWaySyncOptions
  ) {
    self.destination = destination
    self.library = library
    self.writer = writer
    self.inventoryStore = inventoryStore
    self.stagingManager = stagingManager
    self.options = options
  }

  public func runSync(pageLimit: Int = 250) async throws -> TwoWaySyncReport {
    var report = TwoWaySyncReport()
    guard options.anyEnabled else { return report }

    var auth = await library.authorizationStatus()
    if auth == .notDetermined {
      auth = await library.requestAuthorizationIfNeeded()
    }
    guard auth.canReadAssets else {
      throw PhotosExtractionError.permissionDenied
    }

    let remoteAssets = try await destination.listRemoteAssets(page: 1, size: pageLimit)
    let localAssets = try await library.fetchAssets(albumName: nil)
    let localByID = Dictionary(uniqueKeysWithValues: localAssets.map { ($0.localIdentifier, $0) })

    let existingEntries = await destination.allIndexedAssets()
    var knownSHA1s = Set(existingEntries.compactMap(\.primarySHA1Base64))

    var albumMapByImmichAssetID: [String: [String]] = [:]
    if options.syncAlbums {
      if let remoteAlbums = try? await destination.listRemoteAlbums() {
        for album in remoteAlbums {
          let detailed = (try? await destination.getRemoteAlbum(id: album.id)) ?? album
          for item in detailed.assets ?? [] {
            albumMapByImmichAssetID[item.id, default: []].append(album.albumName)
          }
        }
      }
    }

    for remote in remoteAssets where remote.isTrashed != true {
      if let indexed = await destination.indexedAsset(forImmichID: remote.id) {
        report.skippedAlreadyIndexed += 1
        if indexed.immichAssetID == remote.id, let localAsset = localByID[indexed.assetID] {
          await applyMetadataDiffs(
            remote: remote, local: localAsset, indexed: indexed, report: &report)
          if options.syncAlbums, let targetAlbums = albumMapByImmichAssetID[remote.id] {
            let localSet = Set(localAsset.albumNames)
            for albumName in targetAlbums where !localSet.contains(albumName) {
              do {
                try await writer.addAsset(
                  localIdentifier: localAsset.localIdentifier, toAlbumNamed: albumName)
                report.albumsSyncedToApple += 1
              } catch {
                report.errors.append(
                  "Album '\(albumName)' sync error for \(remote.id): \(error.localizedDescription)")
              }
            }
          }
        }
        continue
      }

      if let checksum = remote.checksum, knownSHA1s.contains(checksum) {
        report.skippedAlreadyIndexed += 1
        continue
      }

      guard options.importNewAssets else { continue }

      do {
        let tempDir = stagingManager.rootURL
          .appendingPathComponent("immich-import-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let origName =
          remote.originalFileName?.isEmpty == false
          ? remote.originalFileName! : "\(remote.id).jpg"
        guard origName != ".", origName != "..", !origName.contains("/"),
          !origName.contains("\0")
        else {
          report.errors.append("Skipped an import with an invalid file name.")
          continue
        }
        let tmpFile = tempDir.appendingPathComponent(origName)
        try await destination.downloadOriginal(assetID: remote.id, to: tmpFile)

        let sha1 = try DigestUtils.sha1Base64(fileURL: tmpFile)
        guard remote.checksum == nil || remote.checksum == sha1 else {
          report.errors.append("An Immich original changed during import. Retry the sync.")
          continue
        }
        guard !knownSHA1s.contains(sha1) else {
          report.skippedAlreadyIndexed += 1
          continue
        }
        let sha256 = try DigestUtils.sha256Hex(fileURL: tmpFile)
        if try inventoryStore.hasVerifiedOriginal(sha256: sha256) {
          knownSHA1s.insert(sha1)
          report.skippedAlreadyIndexed += 1
          continue
        }
        let byteSize =
          (try? FileManager.default.attributesOfItem(atPath: tmpFile.path)[.size] as? Int64) ?? 0
        let isVideo = (remote.type ?? "").uppercased() == "VIDEO"
        let createdDate =
          Self.parseISO(remote.exifInfo?.dateTimeOriginal)
          ?? Self.parseISO(remote.fileCreatedAt)
        let albums = albumMapByImmichAssetID[remote.id] ?? []

        let newLocalID = try await writer.importMediaFile(
          tmpFile,
          isVideo: isVideo,
          creationDate: createdDate,
          latitude: remote.exifInfo?.latitude,
          longitude: remote.exifInfo?.longitude,
          isFavorite: remote.isFavorite ?? false,
          albumNames: options.syncAlbums ? albums : []
        )

        knownSHA1s.insert(sha1)
        let comp = ManifestComponent(
          role: isVideo ? "original_video" : "original_photo",
          filename: origName,
          byteSize: byteSize,
          sha256: sha256,
          originalFilename: origName
        )
        let effectiveAlbums = options.syncAlbums ? albums : []
        let syntheticDesc = PhotosAssetDescriptor(
          localIdentifier: newLocalID,
          creationDate: createdDate ?? Date(),
          mediaType: isVideo ? "video" : "image",
          isFavorite: remote.isFavorite ?? false,
          latitude: remote.exifInfo?.latitude,
          longitude: remote.exifInfo?.longitude,
          albumNames: effectiveAlbums,
          caption: nil,
          resources: [
            PhotosResourceDescriptor(
              kind: isVideo ? .originalVideo : .originalPhoto,
              archivedFilename: origName,
              originalFilename: origName,
              uti: isVideo ? "public.movie" : "public.image"
            )
          ]
        )
        let fp = try SidecarWriter.computeRevisionFingerprint(
          asset: syntheticDesc, componentDigests: [comp])
        let revName = SidecarWriter.revisionDirectoryName(revisionNumber: 1, fingerprint: fp)
        let manifest = ArchiveManifest(
          assetID: newLocalID,
          revisionName: revName,
          revisionNumber: 1,
          revisionFingerprint: fp,
          effectiveCreationDate: syntheticDesc.creationDate,
          mediaType: syntheticDesc.mediaType,
          caption: nil,
          albumNames: effectiveAlbums,
          latitude: remote.exifInfo?.latitude,
          longitude: remote.exifInfo?.longitude,
          isFavorite: syntheticDesc.isFavorite,
          // The receipt stays local. PhotoKit imports the original without a caption change.
          sourceNotice: SourceNotice.text(for: "immich"),
          components: [comp]
        )

        try inventoryStore.upsertDiscoveredAsset(syntheticDesc)
        try inventoryStore.recordVerifiedRevision(
          assetID: newLocalID,
          relativeAssetDir: syntheticDesc.relativeArchiveDirectory,
          manifest: manifest,
          destinationID: destination.id,
          verifiedAt: Date()
        )
        try await destination.recordExternalIndexUpdate(
          ImmichIndexedAsset(
            assetID: newLocalID,
            relativeAssetDir: syntheticDesc.relativeArchiveDirectory,
            immichAssetID: remote.id,
            primarySHA1Base64: sha1,
            revisionName: revName,
            revisionNumber: 1,
            revisionFingerprint: fp,
            manifest: manifest,
            updatedAt: Date()
          )
        )
        report.importedAssets += 1
      } catch {
        report.errors.append("Import failed for \(remote.id): \(error.localizedDescription)")
      }
    }

    return report
  }

  private func applyMetadataDiffs(
    remote: ImmichRemoteAsset,
    local: PhotosAssetDescriptor,
    indexed: ImmichIndexedAsset,
    report: inout TwoWaySyncReport
  ) async {
    var favUpdate: Bool?
    var dateUpdate: Date?
    var latUpdate: Double?
    var lonUpdate: Double?

    let edits = LibraryEdits(
      baseline: indexed.manifest, localFavorite: local.isFavorite,
      localDate: local.creationDate, latitude: local.latitude, longitude: local.longitude,
      remote: remote, preferred: options.preferredLibrary ?? .immich)
    if options.syncFavorites && edits.favorite == .immich {
      favUpdate = remote.isFavorite
    }
    if options.syncDatesAndLocations {
      if edits.date == .immich { dateUpdate = edits.remoteDate }
      if edits.location == .immich {
        latUpdate = remote.exifInfo?.latitude
        lonUpdate = remote.exifInfo?.longitude
      }
    }

    guard favUpdate != nil || dateUpdate != nil || latUpdate != nil else { return }

    do {
      try await writer.updateAssetMetadata(
        localIdentifier: local.localIdentifier,
        isFavorite: favUpdate,
        creationDate: dateUpdate,
        latitude: latUpdate,
        longitude: lonUpdate
      )
      var accepted = indexed
      if let favUpdate { accepted.manifest?.isFavorite = favUpdate }
      if let dateUpdate { accepted.manifest?.effectiveCreationDate = dateUpdate }
      if let latUpdate, let lonUpdate {
        accepted.manifest?.latitude = latUpdate
        accepted.manifest?.longitude = lonUpdate
      }
      try await destination.recordExternalIndexUpdate(accepted)
      if favUpdate != nil { report.favoritesSyncedToApple += 1 }
      if dateUpdate != nil || latUpdate != nil { report.datesOrLocationsSyncedToApple += 1 }
    } catch {
      report.errors.append(
        "Metadata sync error for \(local.localIdentifier): \(error.localizedDescription)")
    }
  }

  private static func parseISO(_ raw: String?) -> Date? {
    guard let raw, !raw.isEmpty else { return nil }
    let f1 = ISO8601DateFormatter()
    f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = f1.date(from: raw) { return d }
    let f2 = ISO8601DateFormatter()
    f2.formatOptions = [.withInternetDateTime]
    return f2.date(from: raw)
  }
}
