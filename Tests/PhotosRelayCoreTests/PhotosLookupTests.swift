import Foundation
import Photos
import Testing

@testable import PhotosRelayCore

@Suite("Assistant photo refresh")
struct PhotosLookupTests {
  private actor Fixture: PhotosLibraryProviding {
    var requests = [String]()
    var status: PhotosAuthorizationState = .limited

    func authorizationStatus() async -> PhotosAuthorizationState { status }
    func requestAuthorizationIfNeeded() async -> PhotosAuthorizationState {
      Issue.record("An assistant must not request new permissions")
      return .denied
    }
    func fetchAssets(albumName: String?) async throws -> [PhotosAssetDescriptor] {
      Issue.record("Refresh must not enumerate the library")
      return []
    }
    func fetchAsset(localIdentifier id: String) async throws -> PhotosAssetDescriptor? {
      requests.append(id)
      if id == "missing" { return nil }
      if id == "revoked" { status = .denied }
      if id == "cancel" { withUnsafeCurrentTask { $0?.cancel() } }
      return PhotosAssetDescriptor(
        localIdentifier: id == "wrong" ? "unrequested" : id,
        creationDate: Date(timeIntervalSince1970: 1), mediaType: "image",
        isHidden: id == "hidden", isTrashed: id == "trashed",
        albumNames: ["Fixture"], searchTokens: ["scenery"], resources: [])
    }
    func exportResource(
      _ resource: PhotosResourceDescriptor, forAssetID assetID: String, to destinationURL: URL,
      allowNetworkAccess: Bool
    ) async throws {
      Issue.record("Refresh must not export resources")
    }
  }

  @Test func returnOnlyRequestedVisiblePhotosOnce() async throws {
    let fixture = Fixture()
    let ids = ["", "b", "wrong", "trashed", "missing", "b", "hidden", "a"]
    let result = try await fixture.fetchVisibleAssets(localIdentifiers: ids)
    #expect(result.map(\.localIdentifier) == ["b", "a"])
    #expect(result.allSatisfy { $0.albumNames == ["Fixture"] && $0.searchTokens == ["scenery"] })
    #expect(await fixture.requests == ["b", "wrong", "trashed", "missing", "hidden", "a"])
  }

  @Test func boundedBatch() async throws {
    let fixture = Fixture()
    let ids = (0..<351).map(String.init)
    let result = try await fixture.fetchVisibleAssets(localIdentifiers: ["0"] + ids)
    #expect(result.map(\.localIdentifier) == Array(ids.prefix(350)))
    #expect(await fixture.requests.count == 350)
  }

  @Test func revocationDuringLookupDiscardsResults() async {
    let fixture = Fixture()
    await #expect(throws: PhotosExtractionError.permissionDenied) {
      try await fixture.fetchVisibleAssets(localIdentifiers: ["revoked"])
    }
    await #expect(throws: PhotosExtractionError.permissionDenied) {
      try await fixture.fetchVisibleAssets(localIdentifiers: ["another"])
    }
    #expect(await fixture.requests == ["revoked"])
  }

  @Test func cancellationStopsLookup() async {
    let fixture = Fixture()
    let task = Task {
      try await fixture.fetchVisibleAssets(localIdentifiers: ["cancel", "another"])
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(await fixture.requests == ["cancel"])
  }

  @Test func cacheRejectsCloudOnlyDegradedOrFailedResults() {
    #expect(LivePhotosLibraryProvider.acceptsCachedPreview([PHImageCancelledKey: false]))
    for key in [PHImageCancelledKey, PHImageResultIsInCloudKey, PHImageResultIsDegradedKey] {
      #expect(!LivePhotosLibraryProvider.acceptsCachedPreview([key: NSNumber(value: true)]))
    }
    #expect(!LivePhotosLibraryProvider.acceptsCachedPreview([PHImageErrorKey: CancellationError()]))
  }
}

extension PhotosLookupTests {
  @Test func currentImageRequiresExactResourceEvenIfFilenamesMatch() {
    func still(_ id: String, _ kind: PhotosResourceKind) -> PhotosResourceDescriptor {
      PhotosResourceDescriptor(
        resourceID: id, kind: kind, archivedFilename: "still.jpg",
        originalFilename: "same.jpg", uti: "public.jpeg", isLocallyAvailable: true)
    }
    let original = still("1", .originalPhoto)
    let edited = still("2", .editedFullSizePhoto)
    let edit = still("3", .adjustmentData)
    let allowed = LivePhotosLibraryProvider.permitsPreviewExport
    #expect(allowed(edited, [original, edited]))
    #expect(allowed(original, [original]))
    #expect(!allowed(edited, [original]))
    #expect(!allowed(edited, [edited, edited]))
    #expect(!allowed(original, [original, edited]))
    #expect(!allowed(original, [original, edit]))
  }
}
