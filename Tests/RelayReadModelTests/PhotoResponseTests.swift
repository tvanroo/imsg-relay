import Foundation
import PhotosRelayCore
import Testing

@testable import RelayReadModel

@Suite("Apple Photos response scope")
struct PhotoResponseTests {
  private actor Library: PhotosLibraryProviding {
    var revision = 0
    var changedID = ""
    var cached = false
    var failCache = false
    var exported: URL?
    var refreshes: [[String]] = []
    var reads = 0

    func change(_ id: String, cache: Bool = false, fail: Bool = false) {
      revision += 1
      changedID = id
      cached = cache
      failCache = fail
    }

    func authorizationStatus() async -> PhotosAuthorizationState { .limited }
    func requestAuthorizationIfNeeded() async -> PhotosAuthorizationState {
      Issue.record("Should not request authorization")
      return .denied
    }

    func fetchAssets(albumName: String?) async throws -> [PhotosAssetDescriptor] {
      Issue.record("Unbounded library scan")
      return []
    }

    func fetchRecentAssets(limit: Int) async throws -> [PhotosAssetDescriptor] {
      #expect(limit <= 500)
      return [asset("A"), asset("B")]
    }

    func fetchAsset(localIdentifier: String) async throws -> PhotosAssetDescriptor? {
      reads += 1
      return asset(localIdentifier)
    }

    func fetchVisibleAssets(localIdentifiers: [String]) async throws -> [PhotosAssetDescriptor] {
      refreshes.append(localIdentifiers)
      return localIdentifiers.map(asset)
    }

    private func asset(_ id: String) -> PhotosAssetDescriptor {
      PhotosAssetDescriptor(
        localIdentifier: id, creationDate: .distantPast,
        modificationDate: Date(timeIntervalSince1970: id == changedID ? Double(revision) : 0),
        mediaType: "image",
        resources: [
          PhotosResourceDescriptor(
            resourceID: id, kind: .originalPhoto, archivedFilename: "photo.jpg",
            originalFilename: "photo.jpg", uti: "public.jpeg", isLocallyAvailable: true)
        ])
    }

    func loadLocalCachedPreviewData(forAssetID assetID: String, maxPixelDimension: Int) async throws
      -> Data?
    {
      if failCache { throw PhotosExtractionError.permissionDenied }
      guard cached else { return nil }
      revision += 1
      return Data([42])
    }

    func exportResource(
      _ resource: PhotosResourceDescriptor, forAssetID assetID: String,
      to url: URL, allowNetworkAccess: Bool
    ) async throws {
      #expect(!allowNetworkAccess)
      #expect(assetID == resource.resourceID)
      exported = url
      try Data([42]).write(to: url)
      revision += 1
    }
  }

  @Test(arguments: [true, false])
  func imageEditedWhileLoading(cache: Bool) async throws {
    let library = Library()
    let adapter = PhotosSourceAdapter(provider: library)
    await library.change("A", cache: cache)
    await #expect(throws: MCPErrorPayload.itemUnavailable()) {
      try await adapter.loadLocalStillImageData(matching: .exact("A"))
    }
    if cache {
      #expect(await library.exported == nil)
    } else {
      let url = try #require(await library.exported)
      #expect(!FileManager.default.fileExists(atPath: url.path))
    }
  }

  @Test func neverRetryDeniedCacheAsOriginal() async {
    let library = Library()
    await library.change("B", fail: true)
    let adapter = PhotosSourceAdapter(provider: library)
    await #expect(throws: MCPErrorPayload.tccRequired()) {
      try await adapter.loadLocalStillImageData(matching: .exact("A"))
    }
    #expect(await library.exported == nil)
  }

  @Test func onlyEmittedAssetsInvalidateQueuedResponses() async throws {
    let library = Library()
    let adapter = PhotosSourceAdapter(provider: library)
    let record = try #require(try await adapter.readPhoto(matching: .exact("A")))
    let checks = MCPAuthorizationChecks()
    try await MCPReadBudget.$checks.withValue(checks) {
      try await adapter.requireCurrent([record, record])
    }
    await library.change("B")
    try await checks.verifyInputs()
    #expect(await library.refreshes == [["A"]])
    await library.change("A")
    await #expect(throws: MCPErrorPayload.serviceUnavailable()) { try await checks.verifyInputs() }
  }

  @Test func boundedMissAndExpiredRead() async throws {
    let library = Library()
    let adapter = PhotosSourceAdapter(provider: library)
    let missing = try await adapter.readPhoto(
      matching: .sha256Digest(Data(repeating: 0, count: 32)))
    #expect(missing == nil)
    await #expect(throws: MCPErrorPayload.serviceUnavailable()) {
      try await MCPReadBudget.$deadline.withValue(.now) {
        try await adapter.readPhoto(matching: .exact("A"))
      }
    }
    #expect(await library.reads == 0)
  }

  @Test func cancelledReadStopsBeforeLookup() async {
    let library = Library()
    let adapter = PhotosSourceAdapter(provider: library)
    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await adapter.readPhoto(matching: .exact("A"))
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(await library.reads == 0)
  }
}
