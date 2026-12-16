import Foundation
import RelayCore

#if os(macOS)
  import AppKit
  import CoreLocation
  import ImageIO
  import Photos
  import UniformTypeIdentifiers
#endif

public protocol PhotosLibraryProviding: Sendable {
  func authorizationStatus() async -> PhotosAuthorizationState
  func requestAuthorizationIfNeeded() async -> PhotosAuthorizationState
  func fetchAssets(albumName: String?) async throws -> [PhotosAssetDescriptor]
  func fetchRecentAssets(limit: Int) async throws -> [PhotosAssetDescriptor]
  func fetchAsset(localIdentifier: String) async throws -> PhotosAssetDescriptor?
  func searchAssets(query: String, limit: Int) async throws -> [PhotosAssetDescriptor]
  func exportResource(
    _ resource: PhotosResourceDescriptor,
    forAssetID assetID: String,
    to destinationURL: URL,
    allowNetworkAccess: Bool
  ) async throws
  func loadLocalCachedPreviewData(
    forAssetID assetID: String,
    maxPixelDimension: Int
  ) async throws -> Data?
}

extension PhotosLibraryProviding {
  public func fetchRecentAssets(limit: Int) async throws -> [PhotosAssetDescriptor] {
    let all = try await fetchAssets(albumName: nil)
    return Array(all.sorted { $0.creationDate > $1.creationDate }.prefix(max(1, limit)))
  }

  public func fetchAsset(localIdentifier: String) async throws -> PhotosAssetDescriptor? {
    let all = try await fetchAssets(albumName: nil)
    return all.first(where: { $0.localIdentifier == localIdentifier })
  }

  public func searchAssets(query: String, limit: Int) async throws -> [PhotosAssetDescriptor] {
    []
  }

  public func loadLocalCachedPreviewData(
    forAssetID assetID: String,
    maxPixelDimension: Int
  ) async throws -> Data? {
    nil
  }
}

#if os(macOS)
  public final class LivePhotosLibraryProvider: PhotosLibraryProviding, @unchecked Sendable {
    private let metadataEnricher: any PhotosMetadataProviding
    private let faultInjector: FaultInjector?

    public init(
      metadataEnricher: any PhotosMetadataProviding,
      faultInjector: FaultInjector? = nil
    ) {
      self.metadataEnricher = metadataEnricher
      self.faultInjector = faultInjector
    }

    public func authorizationStatus() async -> PhotosAuthorizationState {
      if let faultInjector, await faultInjector.simulatePhotosAccessDenied {
        return .denied
      }
      return Self.mapStatus(PHPhotoLibrary.authorizationStatus(for: .readWrite))
    }

    public func requestAuthorizationIfNeeded() async -> PhotosAuthorizationState {
      if let faultInjector, await faultInjector.simulatePhotosAccessDenied {
        return .denied
      }
      let current = PHPhotoLibrary.authorizationStatus(for: .readWrite)
      if current != .notDetermined {
        return Self.mapStatus(current)
      }
      let granted = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
      return Self.mapStatus(granted)
    }

    public func fetchAssets(albumName: String?) async throws -> [PhotosAssetDescriptor] {
      var auth = await authorizationStatus()
      if auth == .notDetermined {
        auth = await requestAuthorizationIfNeeded()
      }
      guard auth.canReadAssets else {
        throw PhotosExtractionError.permissionDenied
      }

      let assetAlbumMap = Self.buildAssetAlbumMembership()
      let fetchedAssets: [PHAsset]
      if let albumName, !albumName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        fetchedAssets = Self.fetchAssetsInAlbum(named: albumName)
      } else {
        let options = PHFetchOptions()
        options.includeHiddenAssets = true
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        let result = PHAsset.fetchAssets(with: options)
        var arr: [PHAsset] = []
        arr.reserveCapacity(result.count)
        result.enumerateObjects { asset, _, _ in
          arr.append(asset)
        }
        fetchedAssets = arr
      }

      var descriptors: [PhotosAssetDescriptor] = []
      descriptors.reserveCapacity(fetchedAssets.count)
      let uuids = fetchedAssets.map {
        ($0.localIdentifier.split(separator: "/").first.map(String.init) ?? $0.localIdentifier)
          .uppercased()
      }
      let enrichment = await metadataEnricher.metadataByUUID(for: uuids)

      for phAsset in fetchedAssets {
        let uuidKey =
          (phAsset.localIdentifier.split(separator: "/").first.map(String.init)
          ?? phAsset.localIdentifier).uppercased()
        let extra = enrichment.records[uuidKey]
        let phResources = PHAssetResource.assetResources(for: phAsset)
        let resourceDescriptors = Self.mapResources(phResources)

        let mediaType = Self.mapMediaType(phAsset.mediaType)
        let subtypes = Self.mapMediaSubtypes(phAsset.mediaSubtypes)
        let loc = phAsset.location

        let desc = PhotosAssetDescriptor(
          localIdentifier: phAsset.localIdentifier,
          creationDate: phAsset.creationDate ?? phAsset.modificationDate
            ?? Date(timeIntervalSince1970: 0),
          modificationDate: phAsset.modificationDate,
          mediaType: mediaType,
          mediaSubtypes: subtypes,
          isFavorite: phAsset.isFavorite,
          isHidden: phAsset.isHidden,
          isTrashed: false,
          latitude: loc?.coordinate.latitude,
          longitude: loc?.coordinate.longitude,
          altitude: loc?.altitude,
          pixelWidth: phAsset.pixelWidth > 0 ? phAsset.pixelWidth : nil,
          pixelHeight: phAsset.pixelHeight > 0 ? phAsset.pixelHeight : nil,
          albumNames: assetAlbumMap[phAsset.localIdentifier] ?? [],
          caption: extra?.caption,
          title: extra?.title,
          keywords: extra?.keywords ?? [],
          faceRegions: extra?.faceRegions ?? [],
          metadataEnrichmentStatus: extra?.status ?? enrichment.overallStatus,
          resources: resourceDescriptors
        )
        descriptors.append(desc)
      }

      return descriptors
    }

    public func fetchRecentAssets(limit: Int) async throws -> [PhotosAssetDescriptor] {
      let auth = await authorizationStatus()
      guard auth.canReadAssets else {
        throw PhotosExtractionError.permissionDenied
      }
      let options = PHFetchOptions()
      options.includeHiddenAssets = false
      options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
      options.fetchLimit = max(1, min(limit, 1000))
      let result = PHAsset.fetchAssets(with: options)
      var phAssets: [PHAsset] = []
      phAssets.reserveCapacity(result.count)
      result.enumerateObjects { phAsset, _, _ in
        phAssets.append(phAsset)
      }
      let uuids = phAssets.map {
        ($0.localIdentifier.split(separator: "/").first.map(String.init) ?? $0.localIdentifier)
          .uppercased()
      }
      let enrichment = await metadataEnricher.metadataByUUID(for: uuids)
      return phAssets.map { phAsset in
        let uuidKey =
          (phAsset.localIdentifier.split(separator: "/").first.map(String.init)
          ?? phAsset.localIdentifier).uppercased()
        return Self.buildFastDescriptor(
          for: phAsset,
          extra: enrichment.records[uuidKey],
          overallStatus: enrichment.overallStatus
        )
      }
    }

    public func fetchAsset(localIdentifier: String) async throws -> PhotosAssetDescriptor? {
      let auth = await authorizationStatus()
      guard auth.canReadAssets else {
        throw PhotosExtractionError.permissionDenied
      }
      let result = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
      guard let phAsset = result.firstObject else {
        return nil
      }
      let uuidKey =
        (phAsset.localIdentifier.split(separator: "/").first.map(String.init)
        ?? phAsset.localIdentifier).uppercased()
      let enrichment = await metadataEnricher.metadataByUUID(for: [uuidKey])
      return Self.buildFastDescriptor(
        for: phAsset,
        extra: enrichment.records[uuidKey],
        overallStatus: enrichment.overallStatus
      )
    }

    public func searchAssets(query: String, limit: Int) async throws -> [PhotosAssetDescriptor] {
      let auth = await authorizationStatus()
      guard auth.canReadAssets else {
        throw PhotosExtractionError.permissionDenied
      }
      let uuids = await metadataEnricher.searchMatchingUUIDs(query: query, limit: limit)
      guard !uuids.isEmpty else { return [] }
      let localIDs = uuids.map { "\($0)/L0/001" }
      let result = PHAsset.fetchAssets(withLocalIdentifiers: localIDs, options: nil)
      var phAssets: [PHAsset] = []
      phAssets.reserveCapacity(result.count)
      result.enumerateObjects { phAsset, _, _ in
        if !phAsset.isHidden {
          phAssets.append(phAsset)
        }
      }
      guard !phAssets.isEmpty else { return [] }
      let foundUUIDs = phAssets.map {
        ($0.localIdentifier.split(separator: "/").first.map(String.init) ?? $0.localIdentifier)
          .uppercased()
      }
      let enrichment = await metadataEnricher.metadataByUUID(for: foundUUIDs)
      return phAssets.map { phAsset in
        let uuidKey =
          (phAsset.localIdentifier.split(separator: "/").first.map(String.init)
          ?? phAsset.localIdentifier).uppercased()
        return Self.buildFastDescriptor(
          for: phAsset,
          extra: enrichment.records[uuidKey],
          overallStatus: enrichment.overallStatus
        )
      }
    }

    private static func buildFastDescriptor(
      for phAsset: PHAsset,
      extra: PhotosMetadataRecord? = nil,
      overallStatus: MetadataEnrichmentStatus = .notRequested
    ) -> PhotosAssetDescriptor {
      let phResources = PHAssetResource.assetResources(for: phAsset)
      let resourceDescriptors = Self.mapResources(phResources)
      let loc = phAsset.location
      return PhotosAssetDescriptor(
        localIdentifier: phAsset.localIdentifier,
        creationDate: phAsset.creationDate ?? phAsset.modificationDate
          ?? Date(timeIntervalSince1970: 0),
        modificationDate: phAsset.modificationDate,
        mediaType: Self.mapMediaType(phAsset.mediaType),
        mediaSubtypes: Self.mapMediaSubtypes(phAsset.mediaSubtypes),
        isFavorite: phAsset.isFavorite,
        isHidden: phAsset.isHidden,
        isTrashed: false,
        latitude: loc?.coordinate.latitude,
        longitude: loc?.coordinate.longitude,
        altitude: loc?.altitude,
        pixelWidth: phAsset.pixelWidth > 0 ? phAsset.pixelWidth : nil,
        pixelHeight: phAsset.pixelHeight > 0 ? phAsset.pixelHeight : nil,
        albumNames: [],
        caption: extra?.caption,
        title: extra?.title,
        keywords: extra?.keywords ?? [],
        faceRegions: extra?.faceRegions ?? [],
        searchTokens: extra?.searchTokens ?? [],
        metadataEnrichmentStatus: extra?.status ?? overallStatus,
        resources: resourceDescriptors
      )
    }

    public func exportResource(
      _ resource: PhotosResourceDescriptor,
      forAssetID assetID: String,
      to destinationURL: URL,
      allowNetworkAccess: Bool
    ) async throws {
      let auth = await authorizationStatus()
      guard auth.canReadAssets else {
        throw PhotosExtractionError.permissionDenied
      }
      if let faultInjector, await faultInjector.isCloudOnly(assetID: assetID), !allowNetworkAccess {
        throw PhotosExtractionError.cloudOriginalMissing(missingComponents: [
          resource.archivedFilename
        ])
      }

      let fetchResult = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil)
      guard let asset = fetchResult.firstObject else {
        throw PhotosExtractionError.exportFailed("Asset no longer present: \(assetID)")
      }
      let resources = PHAssetResource.assetResources(for: asset)
      guard
        let matched = resources.first(where: { Self.resourceKey($0) == resource.resourceID })
          ?? resources.first(where: { $0.originalFilename == resource.originalFilename })
      else {
        throw PhotosExtractionError.cloudOriginalMissing(missingComponents: [
          resource.archivedFilename
        ])
      }

      let options = PHAssetResourceRequestOptions()
      options.isNetworkAccessAllowed = allowNetworkAccess

      let fm = FileManager.default
      if fm.fileExists(atPath: destinationURL.path) {
        try fm.removeItem(at: destinationURL)
      }

      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, Error>) in
        PHAssetResourceManager.default().writeData(
          for: matched,
          toFile: destinationURL,
          options: options
        ) { error in
          if let error = error as NSError? {
            if error.domain == PHPhotosError.errorDomain,
              error.code == PHPhotosError.networkAccessRequired.rawValue
            {
              continuation.resume(
                throwing: PhotosExtractionError.cloudOriginalMissing(
                  missingComponents: [resource.archivedFilename]))
            } else {
              continuation.resume(
                throwing: PhotosExtractionError.exportFailed(error.localizedDescription))
            }
          } else {
            continuation.resume()
          }
        }
      }
    }

    public func loadLocalCachedPreviewData(
      forAssetID assetID: String,
      maxPixelDimension: Int
    ) async throws -> Data? {
      let auth = await authorizationStatus()
      guard auth.canReadAssets else {
        throw PhotosExtractionError.permissionDenied
      }
      let fetchResult = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil)
      guard let phAsset = fetchResult.firstObject else {
        return nil
      }
      let clampedDim = max(64, min(maxPixelDimension, 2048))
      let targetSize = CGSize(width: clampedDim, height: clampedDim)

      // Try locally cached high-quality preview first, then fall back to fast local thumbnail.
      // Strictly isNetworkAccessAllowed = false so we NEVER trigger iCloud downloads.
      for deliveryMode in [PHImageRequestOptionsDeliveryMode.highQualityFormat, .fastFormat] {
        if let cgImage = await Self.requestLocalCachedCGImage(
          for: phAsset,
          targetSize: targetSize,
          deliveryMode: deliveryMode
        ) {
          if let data = Self.encodeJPEGWithAssetMetadata(cgImage: cgImage, asset: phAsset) {
            return data
          }
        }
      }
      return nil
    }

    private static func requestLocalCachedCGImage(
      for asset: PHAsset,
      targetSize: CGSize,
      deliveryMode: PHImageRequestOptionsDeliveryMode
    ) async -> CGImage? {
      let options = PHImageRequestOptions()
      options.isNetworkAccessAllowed = false
      options.deliveryMode = deliveryMode
      options.resizeMode = .fast
      options.isSynchronous = false

      return await withCheckedContinuation { continuation in
        let lock = NSLock()
        var resumed = false
        PHImageManager.default().requestImage(
          for: asset,
          targetSize: targetSize,
          contentMode: .aspectFit,
          options: options
        ) { image, _ in
          lock.lock()
          defer { lock.unlock() }
          guard !resumed else { return }
          resumed = true
          let cgImage = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
          continuation.resume(returning: cgImage)
        }
      }
    }

    private static func encodeJPEGWithAssetMetadata(cgImage: CGImage, asset: PHAsset) -> Data? {
      let outData = NSMutableData()
      guard
        let destination = CGImageDestinationCreateWithData(
          outData,
          UTType.jpeg.identifier as CFString,
          1,
          nil
        )
      else {
        return nil
      }
      var props: [CFString: Any] = [
        kCGImageDestinationLossyCompressionQuality: 0.85
      ]
      if let creationDate = asset.creationDate {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        let exifDate = formatter.string(from: creationDate)
        props[kCGImagePropertyExifDictionary] = [
          kCGImagePropertyExifDateTimeOriginal: exifDate,
          kCGImagePropertyExifDateTimeDigitized: exifDate,
        ]
      }
      if let location = asset.location {
        let lat = location.coordinate.latitude
        let lon = location.coordinate.longitude
        var gps: [CFString: Any] = [
          kCGImagePropertyGPSLatitude: abs(lat),
          kCGImagePropertyGPSLatitudeRef: lat >= 0 ? "N" : "S",
          kCGImagePropertyGPSLongitude: abs(lon),
          kCGImagePropertyGPSLongitudeRef: lon >= 0 ? "E" : "W",
        ]
        if location.verticalAccuracy >= 0 {
          gps[kCGImagePropertyGPSAltitude] = abs(location.altitude)
          gps[kCGImagePropertyGPSAltitudeRef] = location.altitude >= 0 ? 0 : 1
        }
        props[kCGImagePropertyGPSDictionary] = gps
      }
      CGImageDestinationAddImage(destination, cgImage, props as CFDictionary)
      guard CGImageDestinationFinalize(destination) else {
        return nil
      }
      return outData as Data
    }

    private static func mapStatus(_ status: PHAuthorizationStatus) -> PhotosAuthorizationState {
      switch status {
      case .notDetermined: return .notDetermined
      case .authorized: return .authorized
      case .limited: return .limited
      case .denied: return .denied
      case .restricted: return .restricted
      @unknown default: return .denied
      }
    }

    private static func fetchAssetsInAlbum(named albumName: String) -> [PHAsset] {
      let colResult = PHAssetCollection.fetchAssetCollections(
        with: .album, subtype: .any, options: nil)
      var matchedCollection: PHAssetCollection?
      colResult.enumerateObjects { col, _, stop in
        if col.localizedTitle == albumName {
          matchedCollection = col
          stop.pointee = true
        }
      }
      guard let collection = matchedCollection else { return [] }
      let options = PHFetchOptions()
      options.includeHiddenAssets = true
      options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
      let assets = PHAsset.fetchAssets(in: collection, options: options)
      var result: [PHAsset] = []
      assets.enumerateObjects { asset, _, _ in
        result.append(asset)
      }
      return result
    }

    private static func buildAssetAlbumMembership() -> [String: [String]] {
      var map: [String: Set<String>] = [:]
      let cols = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
      cols.enumerateObjects { col, _, _ in
        guard let title = col.localizedTitle, !title.isEmpty else { return }
        let assets = PHAsset.fetchAssets(in: col, options: nil)
        assets.enumerateObjects { asset, _, _ in
          map[asset.localIdentifier, default: []].insert(title)
        }
      }
      return map.mapValues { $0.sorted() }
    }

    private static func mapMediaType(_ type: PHAssetMediaType) -> String {
      switch type {
      case .image: return "image"
      case .video: return "video"
      case .audio: return "audio"
      case .unknown: return "unknown"
      @unknown default: return "unknown"
      }
    }

    private static func mapMediaSubtypes(_ subtypes: PHAssetMediaSubtype) -> [String] {
      var list: [String] = []
      if subtypes.contains(.photoLive) { list.append("live_photo") }
      if subtypes.contains(.photoPanorama) { list.append("panorama") }
      if subtypes.contains(.photoHDR) { list.append("hdr") }
      if subtypes.contains(.photoScreenshot) { list.append("screenshot") }
      if subtypes.contains(.photoDepthEffect) { list.append("portrait") }
      if subtypes.contains(.videoHighFrameRate) { list.append("slo_mo") }
      if subtypes.contains(.videoTimelapse) { list.append("timelapse") }
      if subtypes.contains(.videoCinematic) { list.append("cinematic") }
      return list
    }

    private static func resourceKey(_ res: PHAssetResource) -> String {
      "\(res.type.rawValue):\(res.originalFilename)"
    }

    private static func mapResources(_ resources: [PHAssetResource]) -> [PhotosResourceDescriptor] {
      var usedNames: [String: Int] = [:]
      return resources.map { res in
        let kind: PhotosResourceKind
        let prefix: String
        switch res.type {
        case .photo:
          kind = .originalPhoto
          prefix = "original"
        case .video:
          kind = .originalVideo
          prefix = "original_video"
        case .pairedVideo:
          kind = .pairedLiveVideo
          prefix = "original_live"
        case .alternatePhoto:
          kind = .alternateRawOrJpeg
          prefix = "alternate"
        case .fullSizePhoto:
          kind = .editedFullSizePhoto
          prefix = "edited"
        case .fullSizeVideo:
          kind = .editedFullSizeVideo
          prefix = "edited_video"
        case .fullSizePairedVideo:
          kind = .editedFullSizePairedVideo
          prefix = "edited_live"
        case .adjustmentData:
          kind = .adjustmentData
          prefix = "adjustment"
        default:
          kind = .other
          prefix = "resource"
        }

        let ext = URL(fileURLWithPath: res.originalFilename).pathExtension.lowercased()
        let fallbackExt: String
        if !ext.isEmpty {
          fallbackExt = ext
        } else if kind == .adjustmentData {
          fallbackExt = "aae"
        } else {
          fallbackExt = UTType(res.uniformTypeIdentifier)?.preferredFilenameExtension ?? "bin"
        }

        let base = "\(prefix).\(fallbackExt)"
        let count = usedNames[base, default: 0]
        usedNames[base] = count + 1
        let archivedName = count == 0 ? base : "\(prefix)_\(count + 1).\(fallbackExt)"

        let isLocal: Bool =
          res.responds(to: NSSelectorFromString("isLocallyAvailable"))
          ? ((res.value(forKey: "isLocallyAvailable") as? Bool) ?? true)
          : true
        let byteSize: Int64? =
          res.responds(to: NSSelectorFromString("fileSize"))
          ? (res.value(forKey: "fileSize") as? NSNumber)?.int64Value
          : nil

        return PhotosResourceDescriptor(
          resourceID: resourceKey(res),
          kind: kind,
          archivedFilename: archivedName,
          originalFilename: res.originalFilename,
          uti: res.uniformTypeIdentifier,
          isLocallyAvailable: isLocal,
          estimatedByteSize: byteSize
        )
      }
    }
  }
#endif

/// Deterministic in-memory Photos library provider for Pass 1 / Pass 2 / Pass 3 tests
/// and offline fixture verification without requiring GUI PhotoKit TCC prompts.
public final class MockPhotosLibraryProvider: PhotosLibraryProviding, @unchecked Sendable {
  private let lock = NSLock()
  private var authState: PhotosAuthorizationState
  private var promptedAuthResult: PhotosAuthorizationState?
  private var assetsByID: [String: PhotosAssetDescriptor] = [:]
  private var assetOrder: [String] = []
  private var payloads: [String: Data] = [:]  // "<assetID>|<resourceID>" -> bytes
  private var cloudOnlyResources: Set<String> = []  // "<assetID>|<resourceID>" or assetID
  private let faultInjector: FaultInjector?

  public init(
    authState: PhotosAuthorizationState = .authorized,
    promptedAuthResult: PhotosAuthorizationState? = nil,
    faultInjector: FaultInjector? = nil
  ) {
    self.authState = authState
    self.promptedAuthResult = promptedAuthResult
    self.faultInjector = faultInjector
  }

  public func setAuthorizationState(_ state: PhotosAuthorizationState) {
    lock.withLock { authState = state }
  }

  public func upsertAsset(_ asset: PhotosAssetDescriptor, componentPayloads: [String: Data]) {
    lock.lock()
    defer { lock.unlock() }
    if assetsByID[asset.localIdentifier] == nil {
      assetOrder.append(asset.localIdentifier)
    }
    assetsByID[asset.localIdentifier] = asset
    for res in asset.resources {
      if let data = componentPayloads[res.archivedFilename]
        ?? componentPayloads[res.originalFilename]
      {
        payloads["\(asset.localIdentifier)|\(res.resourceID)"] = data
      }
    }
  }

  public func removeAsset(localIdentifier: String) {
    lock.lock()
    defer { lock.unlock() }
    assetsByID.removeValue(forKey: localIdentifier)
    assetOrder.removeAll { $0 == localIdentifier }
  }

  public func markCloudOnly(assetID: String, archivedFilename: String? = nil) {
    lock.lock()
    defer { lock.unlock() }
    if let archivedFilename {
      cloudOnlyResources.insert("\(assetID)|file|\(archivedFilename)")
    } else {
      cloudOnlyResources.insert(assetID)
    }
  }

  public func authorizationStatus() async -> PhotosAuthorizationState {
    if let faultInjector, await faultInjector.simulatePhotosAccessDenied {
      return .denied
    }
    return lock.withLock { authState }
  }

  public func requestAuthorizationIfNeeded() async -> PhotosAuthorizationState {
    if let faultInjector, await faultInjector.simulatePhotosAccessDenied {
      return .denied
    }
    return lock.withLock {
      if authState == .notDetermined, let prompted = promptedAuthResult {
        authState = prompted
      }
      return authState
    }
  }

  public func fetchAssets(albumName: String?) async throws -> [PhotosAssetDescriptor] {
    var auth = await authorizationStatus()
    if auth == .notDetermined {
      auth = await requestAuthorizationIfNeeded()
    }
    guard auth.canReadAssets else {
      throw PhotosExtractionError.permissionDenied
    }
    return lock.withLock {
      let all = assetOrder.compactMap { assetsByID[$0] }
      guard let albumName, !albumName.isEmpty else {
        return all
      }
      return all.filter { $0.albumNames.contains(albumName) }
    }
  }

  public func exportResource(
    _ resource: PhotosResourceDescriptor,
    forAssetID assetID: String,
    to destinationURL: URL,
    allowNetworkAccess: Bool
  ) async throws {
    let auth = await authorizationStatus()
    guard auth.canReadAssets else {
      throw PhotosExtractionError.permissionDenied
    }

    if let faultInjector, await faultInjector.isCloudOnly(assetID: assetID), !allowNetworkAccess {
      throw PhotosExtractionError.cloudOriginalMissing(missingComponents: [
        resource.archivedFilename
      ])
    }

    let data: Data? = lock.withLock {
      if !allowNetworkAccess && !resource.isLocallyAvailable {
        return nil
      }
      if !allowNetworkAccess
        && (cloudOnlyResources.contains(assetID)
          || cloudOnlyResources.contains("\(assetID)|file|\(resource.archivedFilename)"))
      {
        return nil
      }
      return payloads["\(assetID)|\(resource.resourceID)"]
    }

    guard let data else {
      throw PhotosExtractionError.cloudOriginalMissing(missingComponents: [
        resource.archivedFilename
      ])
    }
    try FileManager.default.createDirectory(
      at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: destinationURL, options: .atomic)
  }
}
