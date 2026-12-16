import Foundation
import PhotosRelayCore

#if os(macOS)
  import UniformTypeIdentifiers
#endif

public enum PhotosProjectionHelper {
  private static let rawExtensions: Set<String> = [
    "dng", "cr2", "cr3", "nef", "nrw", "arw", "srf", "sr2", "orf", "raf", "rw2", "raw", "pef",
    "srw", "3fr",
  ]

  public static func classifyMediaType(for asset: PhotosAssetDescriptor) -> MCPPhotoMediaType? {
    switch asset.mediaType.lowercased() {
    case "video":
      return .video
    case "image":
      if isRawAsset(asset) {
        return .raw
      }
      if asset.mediaSubtypes.contains(where: { $0 == "live_photo" || $0 == "live" })
        || asset.resources.contains(where: {
          $0.kind == .pairedLiveVideo || $0.kind == .editedFullSizePairedVideo
        })
      {
        return .live
      }
      return .image
    default:
      return nil
    }
  }

  public static func isRawAsset(_ asset: PhotosAssetDescriptor) -> Bool {
    if asset.mediaSubtypes.contains("raw") { return true }
    let primary = primaryStillResource(for: asset)
    if let primary {
      if isRawResource(primary) { return true }
    }
    return false
  }

  public static func isRawResource(_ resource: PhotosResourceDescriptor) -> Bool {
    let ext = URL(fileURLWithPath: resource.originalFilename).pathExtension.lowercased()
    if rawExtensions.contains(ext) { return true }
    #if os(macOS)
      if let utType = UTType(resource.uti), utType.conforms(to: .rawImage) {
        return true
      }
    #endif
    return resource.uti.lowercased().contains("raw-image")
  }

  public static func primaryStillResource(for asset: PhotosAssetDescriptor)
    -> PhotosResourceDescriptor?
  {
    asset.resources.first(where: { $0.kind == .editedFullSizePhoto && $0.isLocallyAvailable })
      ?? asset.resources.first(where: { $0.kind == .originalPhoto && $0.isLocallyAvailable })
      ?? asset.resources.first(where: { $0.kind == .editedFullSizePhoto })
      ?? asset.resources.first(where: { $0.kind == .originalPhoto })
  }

  public static func normalize(asset: PhotosAssetDescriptor) -> NormalizedSourceRecord? {
    guard !asset.isHidden, !asset.isTrashed,
      let mediaType = classifyMediaType(for: asset)
    else {
      return nil
    }
    let width = max(1, asset.pixelWidth ?? 1)
    let height = max(1, asset.pixelHeight ?? 1)
    let cleanTitle =
      (asset.title?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
        $0.isEmpty ? nil : $0
      }
      ?? (asset.caption?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
        $0.isEmpty ? nil : $0
      }
      ?? primaryStillResource(for: asset)?.originalFilename
      ?? asset.resources.first?.originalFilename
      ?? "Photo"
    let albumSummary = asset.albumNames.filter {
      !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    let peopleSummary = Array(
      Set(
        asset.faceRegions.map { $0.personName.trimmingCharacters(in: .whitespacesAndNewlines) }
          .filter { !$0.isEmpty }
      )
    ).sorted()
    let mlTokens = asset.searchTokens.prefix(12).map { $0 }

    var snippetParts: [String] = []
    if let cap = asset.caption?.trimmingCharacters(in: .whitespacesAndNewlines), !cap.isEmpty {
      snippetParts.append(cap)
    }
    snippetParts.append("\(mediaType.rawValue) (\(width)x\(height))")
    if asset.isFavorite {
      snippetParts.append("favorite")
    }
    if let lat = asset.latitude, let lon = asset.longitude {
      snippetParts.append(String(format: "GPS: %.5f, %.5f", lat, lon))
    }
    if !peopleSummary.isEmpty {
      snippetParts.append("People: \(peopleSummary.joined(separator: ", "))")
    }
    if !albumSummary.isEmpty {
      snippetParts.append("Albums: \(albumSummary.joined(separator: ", "))")
    }
    if !mlTokens.isEmpty {
      snippetParts.append("Tags: \(mlTokens.joined(separator: ", "))")
    }
    let snippet = snippetParts.joined(separator: " • ")

    let stillResource = primaryStillResource(for: asset)
    let isPreviewableStill = (mediaType == .image || mediaType == .live)
    let previewable = isPreviewableStill && (stillResource?.isLocallyAvailable ?? false)

    var searchFields = [cleanTitle, snippet]
    searchFields.append(contentsOf: albumSummary)
    searchFields.append(contentsOf: asset.keywords)
    searchFields.append(contentsOf: peopleSummary)
    searchFields.append(contentsOf: asset.searchTokens)
    if !asset.searchTokens.isEmpty {
      searchFields.append(asset.searchTokens.joined(separator: " "))
    }

    return NormalizedSourceRecord(
      source: .photos,
      rawRecordKey: asset.localIdentifier,
      timestamp: asset.creationDate,
      title: cleanTitle,
      snippet: snippet,
      hasPreview: previewable,
      searchableFields: searchFields,
      payload: .photo(
        mediaType: mediaType,
        width: width,
        height: height,
        albumNames: albumSummary
      )
    )
  }
}

public final class PhotosSourceAdapter: PhotosSourceReading, @unchecked Sendable {
  private let provider: any PhotosLibraryProviding

  public init(provider: any PhotosLibraryProviding) {
    self.provider = provider
  }

  public func listPhotos() async throws -> [NormalizedSourceRecord] {
    let assets = try await fetchRecentAuthorizedAssets(limit: 250)
    return assets.compactMap(PhotosProjectionHelper.normalize(asset:))
      .sorted(by: NormalizedSourceRecord.newestFirstOrder)
  }

  public func searchPhotos(query: String) async throws -> [NormalizedSourceRecord] {
    let auth = await provider.authorizationStatus()
    guard auth.canReadAssets else {
      throw MCPErrorPayload.tccRequired()
    }
    var byID: [String: PhotosAssetDescriptor] = [:]
    let matched = (try? await provider.searchAssets(query: query, limit: 100)) ?? []
    for asset in matched {
      byID[asset.localIdentifier] = asset
    }
    let recent = (try? await provider.fetchRecentAssets(limit: 250)) ?? []
    for asset in recent where byID[asset.localIdentifier] == nil {
      byID[asset.localIdentifier] = asset
    }
    return byID.values.compactMap(PhotosProjectionHelper.normalize(asset:))
      .sorted(by: NormalizedSourceRecord.newestFirstOrder)
  }

  public func readPhoto(matching keyMatch: MCPRecordKeyMatch) async throws
    -> NormalizedSourceRecord?
  {
    guard let matched = try await fetchAuthorizedAsset(matching: keyMatch) else {
      return nil
    }
    return PhotosProjectionHelper.normalize(asset: matched)
  }

  public func loadLocalStillImageData(matching keyMatch: MCPRecordKeyMatch) async throws -> Data {
    guard let asset = try await fetchAuthorizedAsset(matching: keyMatch),
      !asset.isHidden, !asset.isTrashed
    else {
      throw MCPErrorPayload.itemUnavailable()
    }

    guard let mediaType = PhotosProjectionHelper.classifyMediaType(for: asset) else {
      throw MCPErrorPayload.previewBlocked()
    }
    guard mediaType == .image || mediaType == .live else {
      throw MCPErrorPayload.previewBlocked()
    }
    guard let resource = PhotosProjectionHelper.primaryStillResource(for: asset) else {
      throw MCPErrorPayload.itemUnavailable()
    }
    guard !PhotosProjectionHelper.isRawResource(resource) else {
      throw MCPErrorPayload.previewBlocked()
    }

    // Fast path (~40ms): use PhotoKit's locally cached 1024px preview with EXIF date & GPS
    // (never triggers iCloud downloads and avoids exporting/decoding 48MP HEIC originals).
    do {
      if let cachedPreview = try await provider.loadLocalCachedPreviewData(
        forAssetID: asset.localIdentifier,
        maxPixelDimension: PhotoPreviewSanitizer.maxPixelDimension
      ), !cachedPreview.isEmpty {
        return cachedPreview
      }
    } catch PhotosExtractionError.permissionDenied {
      throw MCPErrorPayload.tccRequired()
    } catch {
      // Fall back to exporting the local original resource below.
    }

    if resource.isLocallyAvailable {
      let tempURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("mr-preview-\(UUID().uuidString)")
      defer { try? FileManager.default.removeItem(at: tempURL) }

      do {
        try await provider.exportResource(
          resource,
          forAssetID: asset.localIdentifier,
          to: tempURL,
          allowNetworkAccess: false
        )
        return try Data(contentsOf: tempURL)
      } catch PhotosExtractionError.permissionDenied {
        throw MCPErrorPayload.tccRequired()
      } catch {
        throw MCPErrorPayload.itemUnavailable()
      }
    }

    throw MCPErrorPayload.itemUnavailable()
  }

  private func fetchRecentAuthorizedAssets(limit: Int) async throws -> [PhotosAssetDescriptor] {
    let auth = await provider.authorizationStatus()
    guard auth.canReadAssets else {
      throw MCPErrorPayload.tccRequired()
    }
    do {
      return try await provider.fetchRecentAssets(limit: limit)
    } catch PhotosExtractionError.permissionDenied {
      throw MCPErrorPayload.tccRequired()
    }
  }

  private func fetchAuthorizedAsset(matching keyMatch: MCPRecordKeyMatch) async throws
    -> PhotosAssetDescriptor?
  {
    let auth = await provider.authorizationStatus()
    guard auth.canReadAssets else {
      throw MCPErrorPayload.tccRequired()
    }
    do {
      if case .exact(let rawID) = keyMatch {
        return try await provider.fetchAsset(localIdentifier: rawID)
      }
      let recent = try await provider.fetchRecentAssets(limit: 500)
      if let found = recent.first(where: { keyMatch.matches($0.localIdentifier) }) {
        return found
      }
      let all = try await provider.fetchAssets(albumName: nil)
      return all.first(where: { keyMatch.matches($0.localIdentifier) })
    } catch PhotosExtractionError.permissionDenied {
      throw MCPErrorPayload.tccRequired()
    }
  }
}
