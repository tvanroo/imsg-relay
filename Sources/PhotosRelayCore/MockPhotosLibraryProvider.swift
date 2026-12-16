import Foundation
import RelayCore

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
