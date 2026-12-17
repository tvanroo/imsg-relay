import Foundation
import RelayCore

public protocol PhotosLibraryProviding: Sendable {
  func authorizationStatus() async -> PhotosAuthorizationState
  func requestAuthorizationIfNeeded() async -> PhotosAuthorizationState
  func fetchAssets(albumName: String?) async throws -> [PhotosAssetDescriptor]
  func fetchRecentAssets(limit: Int) async throws -> [PhotosAssetDescriptor]
  func fetchAsset(localIdentifier: String) async throws -> PhotosAssetDescriptor?
  func fetchVisibleAssets(localIdentifiers: [String]) async throws -> [PhotosAssetDescriptor]
  func searchAssets(query: String, limit: Int) async throws -> [PhotosAssetDescriptor]
  func exportVisibleStill(
    _ resource: PhotosResourceDescriptor, forAssetID assetID: String, to url: URL
  ) async throws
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

// One assistant search combines up to 100 matches and 250 recent assets.
func visibleLookupIDs(_ identifiers: [String]) throws -> [String] {
  try Task.checkCancellation()
  var seen = Set<String>()
  var ids: [String] = []
  for id in identifiers.prefix(1000) {
    try Task.checkCancellation()
    guard !id.isEmpty, id.utf8.count <= 1024, seen.insert(id).inserted else { continue }
    ids.append(id)
    if ids.count == 350 { break }
  }
  return ids
}

extension PhotosLibraryProviding {
  public func exportVisibleStill(
    _ resource: PhotosResourceDescriptor, forAssetID assetID: String, to url: URL
  ) async throws {
    try await exportResource(resource, forAssetID: assetID, to: url, allowNetworkAccess: false)
  }

  public func fetchVisibleAssets(localIdentifiers: [String]) async throws -> [PhotosAssetDescriptor]
  {
    let ids = try visibleLookupIDs(localIdentifiers)
    guard !ids.isEmpty else { return [] }
    try await requireVisibleAccess()
    var assets: [PhotosAssetDescriptor] = []
    for id in ids {
      try Task.checkCancellation()
      if let asset = try await fetchAsset(localIdentifier: id),
        asset.localIdentifier.utf8.elementsEqual(id.utf8), !asset.isHidden, !asset.isTrashed
      {
        assets.append(asset)
      }
    }
    try await requireVisibleAccess()
    return assets
  }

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
