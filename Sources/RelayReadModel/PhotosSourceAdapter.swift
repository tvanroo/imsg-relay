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
    asset.resources.first(where: { $0.kind == .editedFullSizePhoto })
      ?? asset.resources.first(where: { $0.kind == .originalPhoto && $0.isLocallyAvailable })
      ?? asset.resources.first(where: { $0.kind == .originalPhoto })
  }

  static func canExport(_ resource: PhotosResourceDescriptor, from asset: PhotosAssetDescriptor)
    -> Bool
  {
    resource.isLocallyAvailable
      && (resource.kind == .editedFullSizePhoto
        || !asset.resources.contains { $0.kind == .adjustmentData })
  }

  public static func normalize(asset: PhotosAssetDescriptor) -> NormalizedSourceRecord? {
    guard !asset.localIdentifier.isEmpty, !asset.isHidden, !asset.isTrashed,
      let mediaType = classifyMediaType(for: asset)
    else {
      return nil
    }
    let width = max(1, asset.pixelWidth ?? 1)
    let height = max(1, asset.pixelHeight ?? 1)
    let display = PhotoDisplayMetadata(asset)
    let cleanTitle = display.title
    let albumSummary = display.albums
    let peopleSummary = display.people
    let mlTokens = display.tokens.prefix(12)

    var snippetParts: [String] = []
    if let cap = display.caption {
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
    let previewable =
      isPreviewableStill && (stillResource.map { canExport($0, from: asset) } ?? false)

    var searchFields = [cleanTitle, snippet]
    searchFields.append(contentsOf: albumSummary)
    searchFields.append(contentsOf: display.keywords)
    searchFields.append(contentsOf: peopleSummary)
    searchFields.append(contentsOf: display.tokens)
    if !display.tokens.isEmpty {
      searchFields.append(display.tokens.joined(separator: " "))
    }

    var record = NormalizedSourceRecord(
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
    record.photoVersion = PhotoReadVersion(asset)
    return record
  }
}

public final class PhotosSourceAdapter: PhotosSourceReading, Sendable {
  private let provider: any PhotosLibraryProviding

  public init(provider: any PhotosLibraryProviding) {
    self.provider = provider
  }

  private func checkAccess() async throws {
    try Task.checkCancellation()
    if let deadline = MCPReadBudget.deadline, ContinuousClock.now >= deadline {
      throw MCPErrorPayload.serviceUnavailable()
    }
    guard await provider.authorizationStatus().canReadAssets else {
      throw MCPErrorPayload.tccRequired()
    }
    try Task.checkCancellation()
  }

  private func authorized<T: Sendable>(_ read: () async throws -> T) async throws -> T {
    try await checkAccess()
    do {
      let result = try await read()
      try await checkAccess()
      return result
    } catch PhotosExtractionError.permissionDenied {
      throw MCPErrorPayload.tccRequired()
    } catch let error as MCPErrorPayload {
      throw error
    } catch {
      try Task.checkCancellation()
      throw MCPErrorPayload.itemUnavailable()
    }
  }

  public func listPhotos() async throws -> [NormalizedSourceRecord] {
    let recent = try await authorized { try await provider.fetchRecentAssets(limit: 250) }
    return records(Array(recent.prefix(250)))
  }

  public func searchPhotos(query: String) async throws -> [NormalizedSourceRecord] {
    let matches = try await authorized { try await provider.searchAssets(query: query, limit: 100) }
    let recent = try await authorized { try await provider.fetchRecentAssets(limit: 250) }
    return records(Array(matches.prefix(100)) + recent.prefix(250))
  }

  private func records(_ assets: [PhotosAssetDescriptor]) -> [NormalizedSourceRecord] {
    Dictionary(grouping: assets, by: \.localIdentifier).values.compactMap { group in
      guard let first = group.first, group.dropFirst().allSatisfy({ $0 == first }) else {
        return nil
      }
      return PhotosProjectionHelper.normalize(asset: first)
    }.sorted(by: NormalizedSourceRecord.newestFirstOrder)
  }

  public func readPhoto(matching keyMatch: MCPRecordKeyMatch) async throws
    -> NormalizedSourceRecord?
  {
    try await fetchAuthorizedAsset(matching: keyMatch).flatMap(
      PhotosProjectionHelper.normalize(asset:))
  }

  private func fetchAuthorizedAsset(matching keyMatch: MCPRecordKeyMatch) async throws
    -> PhotosAssetDescriptor?
  {
    try await authorized {
      if case .exact(let rawID) = keyMatch {
        guard !rawID.isEmpty, rawID.utf8.count <= 1024,
          let asset = try await provider.fetchAsset(localIdentifier: rawID),
          asset.localIdentifier.utf8.elementsEqual(rawID.utf8)
        else { return nil }
        return asset
      }
      let recent = try await provider.fetchRecentAssets(limit: 500)
      let matches = recent.prefix(500).filter { keyMatch.matches($0.localIdentifier) }
      return matches.count == 1 ? matches.first : nil
    }
  }

  public func loadLocalStillImageData(matching keyMatch: MCPRecordKeyMatch) async throws -> Data {
    try await checkedStill(matching: keyMatch).data
  }

  func checkedStill(matching keyMatch: MCPRecordKeyMatch) async throws
    -> (data: Data, record: NormalizedSourceRecord)
  {
    guard let asset = try await fetchAuthorizedAsset(matching: keyMatch),
      let record = PhotosProjectionHelper.normalize(asset: asset)
    else { throw MCPErrorPayload.itemUnavailable() }
    guard case .photo(let type, _, _, _) = record.payload, type == .image || type == .live
    else { throw MCPErrorPayload.previewBlocked() }
    guard let resource = PhotosProjectionHelper.primaryStillResource(for: asset) else {
      throw MCPErrorPayload.itemUnavailable()
    }
    guard !PhotosProjectionHelper.isRawResource(resource) else {
      throw MCPErrorPayload.previewBlocked()
    }

    let cached = try await authorized {
      try await provider.loadLocalCachedPreviewData(
        forAssetID: asset.localIdentifier,
        maxPixelDimension: PhotoPreviewSanitizer.maxPixelDimension)
    }
    let data: Data
    if let cached, !cached.isEmpty {
      data = cached
    } else {
      guard PhotosProjectionHelper.canExport(resource, from: asset) else {
        throw MCPErrorPayload.itemUnavailable()
      }
      try await verify([record])
      data = try await authorized {
        let url = FileManager.default.temporaryDirectory
          .appendingPathComponent("mr-preview-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        try await provider.exportVisibleStill(resource, forAssetID: asset.localIdentifier, to: url)
        try Task.checkCancellation()
        return try Data(contentsOf: url)
      }
    }
    try await verify([record])
    return (data, record)
  }

  // Validate only the items in the outgoing response, including all earlier sheet tiles.
  func requireCurrent(_ records: [NormalizedSourceRecord]) async throws {
    guard !records.isEmpty else { return }
    if let checks = MCPReadBudget.checks {
      checks.requireInput { [self] in try await verify(records) }
    } else {
      try await verify(records)
    }
  }

  private func verify(_ records: [NormalizedSourceRecord]) async throws {
    let ids = Set(records.map(\.rawRecordKey))
    let assets = try await authorized {
      try await provider.fetchVisibleAssets(localIdentifiers: ids.sorted())
    }
    var current: [String: NormalizedSourceRecord] = [:]
    for asset in assets {
      guard ids.contains(asset.localIdentifier), current[asset.localIdentifier] == nil,
        let record = PhotosProjectionHelper.normalize(asset: asset)
      else { throw MCPErrorPayload.itemUnavailable() }
      current[asset.localIdentifier] = record
    }
    guard records.allSatisfy({ current[$0.rawRecordKey] == $0 }) else {
      throw MCPErrorPayload.itemUnavailable()
    }
  }
}
