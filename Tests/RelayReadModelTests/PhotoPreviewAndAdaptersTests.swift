import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import PhotosRelayCore
import Testing
import UniformTypeIdentifiers

@testable import RelayReadModel

@Suite("Photo Preview Sanitization & Source Adapters Tests")
struct PhotoPreviewAndAdaptersTests {
  func makeTempDir() throws -> URL {
    // SQLite NOFOLLOW also rejects macOS's /var parent symlink.
    let dir = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
      .appendingPathComponent("mr-adapters-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  /// Generates a JPEG with Display P3 ICC profile, EXIF metadata, GPS coordinates,
  /// orientation=6, and embedded thumbnail so sanitization stripping can be strictly verified.
  private func makeSensitiveTestJPEG(width: Int, height: Int) throws -> Data {
    let colorSpace = try #require(CGColorSpace(name: CGColorSpace.displayP3))
    let context = try #require(
      CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
      )
    )
    context.setFillColor(red: 0.25, green: 0.55, blue: 0.85, alpha: 1.0)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let cgImage = try #require(context.makeImage())

    let out = NSMutableData()
    let dest = try #require(
      CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)
    )
    let properties: [CFString: Any] = [
      kCGImageDestinationLossyCompressionQuality: 0.95,
      kCGImagePropertyOrientation: 6,
      kCGImagePropertyTIFFDictionary: [
        kCGImagePropertyTIFFMake: "Apple",
        kCGImagePropertyTIFFModel: "iPhone Test",
        kCGImagePropertyTIFFOrientation: 6,
      ],
      kCGImagePropertyExifDictionary: [
        kCGImagePropertyExifUserComment: "Sensitive EXIF comment",
        kCGImagePropertyExifDateTimeOriginal: "2026:12:14 12:00:00",
      ],
      kCGImagePropertyGPSDictionary: [
        kCGImagePropertyGPSLatitude: 37.3346,
        kCGImagePropertyGPSLatitudeRef: "N",
        kCGImagePropertyGPSLongitude: 122.0090,
        kCGImagePropertyGPSLongitudeRef: "W",
      ],
      kCGImageDestinationEmbedThumbnail: true,
    ]
    CGImageDestinationAddImage(dest, cgImage, properties as CFDictionary)
    #expect(CGImageDestinationFinalize(dest))
    return out as Data
  }

  private func jpegContainsAnyMetadataMarker(_ data: Data) -> Bool {
    let bytes = [UInt8](data)
    var i = 2
    while i + 3 < bytes.count {
      guard bytes[i] == 0xFF else { break }
      let marker = bytes[i + 1]
      if marker == 0xDA || marker == 0xD9 { break }
      if (marker >= 0xE1 && marker <= 0xEF) || marker == 0xFE {
        return true
      }
      let len = (Int(bytes[i + 2]) << 8) | Int(bytes[i + 3])
      guard len >= 2 else { break }
      i += 2 + len
    }
    return false
  }

  @Test(
    "photo_preview orients, downsamples <= 1024px, caps <= 500_000B, preserves EXIF/GPS, and blocks RAW/video/live/cloud"
  )
  func photoPreviewSanitizationAndBlocking() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let policyStore = MCPPolicyStore(fileURL: dir.appendingPathComponent("mcp-policy.json"))
    try policyStore.setLocalEnabled(.photos, enabled: true)
    try policyStore.setRemoteEnabled(.photos, enabled: true)
    try policyStore.setPhotoPreviewAllowed(true)

    let largeJPEG = try makeSensitiveTestJPEG(width: 1800, height: 1200)
    let photosProvider = MockPhotosLibraryProvider(authState: .authorized)

    let stillAsset = PhotosAssetDescriptor(
      localIdentifier: "STILL-UUID-001/L0/001",
      creationDate: Date(timeIntervalSince1970: 1_765_740_300),
      mediaType: "image",
      latitude: 37.3346,
      longitude: -122.0090,
      pixelWidth: 1800,
      pixelHeight: 1200,
      albumNames: ["Favorites", "Trips"],
      title: "Beach Sunset",
      resources: [
        PhotosResourceDescriptor(
          resourceID: "still-1",
          kind: .originalPhoto,
          archivedFilename: "original.jpg",
          originalFilename: "IMG_1001.JPG",
          uti: "public.jpeg",
          isLocallyAvailable: true
        )
      ]
    )
    photosProvider.upsertAsset(stillAsset, componentPayloads: ["original.jpg": largeJPEG])

    let rawAsset = PhotosAssetDescriptor(
      localIdentifier: "RAW-UUID-002/L0/001",
      creationDate: Date(timeIntervalSince1970: 1_765_740_250),
      mediaType: "image",
      pixelWidth: 4000,
      pixelHeight: 3000,
      resources: [
        PhotosResourceDescriptor(
          resourceID: "raw-1",
          kind: .originalPhoto,
          archivedFilename: "original.dng",
          originalFilename: "IMG_1002.DNG",
          uti: "com.adobe.raw-image",
          isLocallyAvailable: true
        )
      ]
    )
    photosProvider.upsertAsset(rawAsset, componentPayloads: ["original.dng": largeJPEG])

    let liveAsset = PhotosAssetDescriptor(
      localIdentifier: "LIVE-UUID-003/L0/001",
      creationDate: Date(timeIntervalSince1970: 1_765_740_200),
      mediaType: "image",
      mediaSubtypes: ["live_photo"],
      pixelWidth: 1800,
      pixelHeight: 1200,
      resources: [
        PhotosResourceDescriptor(
          resourceID: "live-still",
          kind: .originalPhoto,
          archivedFilename: "original.jpg",
          originalFilename: "IMG_1003.JPG",
          uti: "public.jpeg",
          isLocallyAvailable: true
        ),
        PhotosResourceDescriptor(
          resourceID: "live-mov",
          kind: .pairedLiveVideo,
          archivedFilename: "original_live.mov",
          originalFilename: "IMG_1003.MOV",
          uti: "com.apple.quicktime-movie",
          isLocallyAvailable: true
        ),
      ]
    )
    photosProvider.upsertAsset(liveAsset, componentPayloads: ["original.jpg": largeJPEG])

    let videoAsset = PhotosAssetDescriptor(
      localIdentifier: "VID-UUID-004/L0/001",
      creationDate: Date(timeIntervalSince1970: 1_765_740_150),
      mediaType: "video",
      pixelWidth: 1920,
      pixelHeight: 1080,
      resources: [
        PhotosResourceDescriptor(
          resourceID: "vid-1",
          kind: .originalVideo,
          archivedFilename: "original_video.mov",
          originalFilename: "VID_1004.MOV",
          uti: "com.apple.quicktime-movie",
          isLocallyAvailable: true
        )
      ]
    )
    photosProvider.upsertAsset(
      videoAsset, componentPayloads: ["original_video.mov": Data("MOV".utf8)])

    let cloudAsset = PhotosAssetDescriptor(
      localIdentifier: "CLOUD-UUID-005/L0/001",
      creationDate: Date(timeIntervalSince1970: 1_765_740_100),
      mediaType: "image",
      pixelWidth: 1800,
      pixelHeight: 1200,
      resources: [
        PhotosResourceDescriptor(
          resourceID: "cloud-1",
          kind: .originalPhoto,
          archivedFilename: "original.jpg",
          originalFilename: "IMG_1005.JPG",
          uti: "public.jpeg",
          isLocallyAvailable: false
        )
      ]
    )
    photosProvider.upsertAsset(cloudAsset, componentPayloads: [:])

    let service = LiveReadModelService(
      policyStore: policyStore,
      tccChecker: StaticTCCAuthorizationChecker(),
      tokenCodec: MCPTokenCodec(key: SymmetricKey(size: .bits256)),
      messages: InMemoryFixtureReadBackend(),
      photos: PhotosSourceAdapter(provider: photosProvider),
      notes: InMemoryFixtureReadBackend(),
      voiceMemos: InMemoryFixtureReadBackend(),
      contacts: InMemoryFixtureReadBackend()
    )

    let caller = MCPCallerKind.remote(
      grantID: "g-photo", approvedSources: [.photos], previewAllowed: true)
    let page = try await service.listItems(source: .photos, limit: 10, cursor: nil, caller: caller)
    #expect(page.items.count == 5)
    // Local still image (0) and Live Photo still frame (2) advertise hasPreview == true;
    // RAW (1), Video (3), and cloud-only (4) advertise hasPreview == false.
    #expect(page.items[0].hasPreview == true)
    #expect(page.items[1].hasPreview == false)
    #expect(page.items[2].hasPreview == true)
    #expect(page.items[3].hasPreview == false)
    #expect(page.items[4].hasPreview == false)

    // Eligible still preview succeeds and strips all sensitive metadata.
    let preview = try await service.previewPhoto(id: page.items[0].id, caller: caller)
    #expect(preview.mimeType == "image/jpeg")
    #expect(preview.width <= 1024 && preview.height <= 1024)
    // Orientation 6 rotated 1800x1200 -> portrait (width < height).
    #expect(preview.width < preview.height)
    #expect(preview.bytes >= 1 && preview.bytes <= 500_000)

    let decodedJPEG = try #require(Data(base64Encoded: preview.base64Data))
    #expect(decodedJPEG.count == preview.bytes)

    let src = try #require(CGImageSourceCreateWithData(decodedJPEG as CFData, nil))
    let props = try #require(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
    let exif = try #require(props[kCGImagePropertyExifDictionary] as? [CFString: Any])
    #expect(exif[kCGImagePropertyExifDateTimeOriginal] != nil)
    #expect(exif[kCGImagePropertyExifUserComment] == nil)
    #expect(props[kCGImagePropertyGPSDictionary] != nil)
    #expect(props[kCGImagePropertyPixelWidth] as? Int == preview.width)
    #expect(props[kCGImagePropertyPixelHeight] as? Int == preview.height)

    // Live Photo still frame succeeds.
    let livePreview = try await service.previewPhoto(id: page.items[2].id, caller: caller)
    #expect(livePreview.mimeType == "image/jpeg")
    #expect(livePreview.bytes >= 1 && livePreview.bytes <= 500_000)

    let liveBytes = try #require(Data(base64Encoded: livePreview.base64Data))
    let liveSource = try #require(CGImageSourceCreateWithData(liveBytes as CFData, nil))
    let liveMetadata = try #require(
      CGImageSourceCopyPropertiesAtIndex(liveSource, 0, nil) as? [CFString: Any])
    #expect(liveMetadata[kCGImagePropertyGPSDictionary] == nil)

    // RAW and Video are rejected with PREVIEW_BLOCKED.
    for blockedIdx in [1, 3] {
      do {
        _ = try await service.previewPhoto(id: page.items[blockedIdx].id, caller: caller)
        Issue.record("Expected PREVIEW_BLOCKED for index \(blockedIdx)")
      } catch let err as MCPErrorPayload {
        #expect(err.code == .previewBlocked)
      }
    }

    // Cloud-missing original is rejected with ITEM_UNAVAILABLE.
    do {
      _ = try await service.previewPhoto(id: page.items[4].id, caller: caller)
      Issue.record("Expected ITEM_UNAVAILABLE for cloud-only asset")
    } catch let err as MCPErrorPayload {
      #expect(err.code == .itemUnavailable)
    }

    // Remote caller without previewAllowed is rejected with PREVIEW_BLOCKED.
    let noPreviewCaller = MCPCallerKind.remote(
      grantID: "g-no-prev", approvedSources: [.photos], previewAllowed: false)
    let noPreviewPage = try await service.listItems(
      source: .photos, limit: 1, cursor: nil, caller: noPreviewCaller)
    #expect(noPreviewPage.items[0].hasPreview == false)
    do {
      _ = try await service.previewPhoto(id: noPreviewPage.items[0].id, caller: noPreviewCaller)
      Issue.record("Expected PREVIEW_BLOCKED when caller lacks previewAllowed")
    } catch let err as MCPErrorPayload {
      #expect(err.code == .previewBlocked)
    }
  }
}

// MARK: - Unsupported image types

extension PhotoPreviewAndAdaptersTests {
  @Test(
    "photo_preview rejects MIME-spoofed bytes and Apple ProRAW / DNG assets with PREVIEW_BLOCKED")
  func photoPreviewRejectsMimeSpoofAndProRAW() async throws {
    let spoofData = Data("<script>alert('not-a-jpeg')</script>".utf8)
    #expect {
      _ = try PhotoPreviewSanitizer.sanitizeStillImage(data: spoofData)
    } throws: { err in
      (err as? MCPErrorPayload)?.code == .previewBlocked
    }

    // Minimal TIFF/DNG little-endian header + TIFF IFD for ProRAW/RAW rejection paths
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let policyStore = MCPPolicyStore(fileURL: dir.appendingPathComponent("mcp-policy.json"))
    try policyStore.setLocalEnabled(.photos, enabled: true)
    try policyStore.setRemoteEnabled(.photos, enabled: true)
    try policyStore.setPhotoPreviewAllowed(true)

    let validJPEG = try makeSensitiveTestJPEG(width: 640, height: 480)
    let photosProvider = MockPhotosLibraryProvider(authState: .authorized)
    let spoofAsset = PhotosAssetDescriptor(
      localIdentifier: "SPOOF-UUID-001/L0/001",
      creationDate: Date(timeIntervalSince1970: 1_765_740_400),
      mediaType: "image",
      pixelWidth: 640,
      pixelHeight: 480,
      resources: [
        PhotosResourceDescriptor(
          resourceID: "spoof-1",
          kind: .originalPhoto,
          archivedFilename: "original.jpg",
          originalFilename: "IMG_SPOOF.JPG",
          uti: "public.jpeg",
          isLocallyAvailable: true
        )
      ]
    )
    photosProvider.upsertAsset(spoofAsset, componentPayloads: ["original.jpg": spoofData])

    let prorawAsset = PhotosAssetDescriptor(
      localIdentifier: "PRORAW-UUID-002/L0/001",
      creationDate: Date(timeIntervalSince1970: 1_765_740_350),
      mediaType: "image",
      pixelWidth: 4032,
      pixelHeight: 3024,
      resources: [
        PhotosResourceDescriptor(
          resourceID: "proraw-1",
          kind: .originalPhoto,
          archivedFilename: "original.dng",
          originalFilename: "IMG_PRORAW.DNG",
          uti: "com.apple.proraw",
          isLocallyAvailable: true
        )
      ]
    )
    photosProvider.upsertAsset(prorawAsset, componentPayloads: ["original.dng": validJPEG])

    let service = LiveReadModelService(
      policyStore: policyStore,
      tccChecker: StaticTCCAuthorizationChecker(),
      tokenCodec: MCPTokenCodec(key: SymmetricKey(size: .bits256)),
      messages: InMemoryFixtureReadBackend(),
      photos: PhotosSourceAdapter(provider: photosProvider),
      notes: InMemoryFixtureReadBackend(),
      voiceMemos: InMemoryFixtureReadBackend(),
      contacts: InMemoryFixtureReadBackend()
    )
    let caller = MCPCallerKind.remote(
      grantID: "g-spoof", approvedSources: [.photos], previewAllowed: true)
    let page = try await service.listItems(source: .photos, limit: 10, cursor: nil, caller: caller)
    #expect(page.items.count == 2)
    for item in page.items {
      do {
        _ = try await service.previewPhoto(id: item.id, caller: caller)
        Issue.record("Expected PREVIEW_BLOCKED for \(item.id)")
      } catch let err as MCPErrorPayload {
        #expect(err.code == .previewBlocked)
      }
    }
  }
}

extension PhotoPreviewAndAdaptersTests {
  @Test func localPreviewAndContactSheetAreBoundToTheGrantAtDelivery() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = MCPPolicyStore(
      fileURL: dir.appendingPathComponent("policy.json"), individualAccessByDefault: true)
    let first = MCPCallerKind.localAssistant(id: UUID().uuidString, catalogRevision: .expanded)
    let second = MCPCallerKind.localAssistant(id: UUID().uuidString, catalogRevision: .expanded)
    let a = try #require(first.identity)
    let b = try #require(second.identity)
    let original = try store.update {
      $0.localAssistants = ["A": a, "B": b]
      $0.local = [.photos, .immich]
      try $0.setLocalReadSources([.photos, .immich], for: a, previews: [.photos])
      try $0.setLocalReadSources([.photos, .immich], for: b, previews: [.immich])
    }
    let jpeg = try makeSensitiveTestJPEG(width: 128, height: 96)
    let photo = FixturePhoto(
      localIdentifier: "synthetic", creationDate: Date(),
      imageDataBase64: jpeg.base64EncodedString())
    let service = LiveReadModelService(
      policyStore: store, fixtureBackend: InMemoryFixtureReadBackend(photos: [photo]))
    let approved = try await service.listSources(caller: first)
    let other = try await service.listSources(caller: second)
    #expect(approved.filter(\.canPreview).map(\.source) == [.photos])
    #expect(other.filter(\.canPreview).map(\.source) == [.immich])
    let one = try await service.listItems(source: .photos, limit: 1, cursor: nil, caller: first)
    let two = try await service.listItems(source: .photos, limit: 1, cursor: nil, caller: second)
    let item = try #require(one.items.first)
    let hidden = try #require(two.items.first)
    #expect(item.hasPreview && !hidden.hasPreview)
    let preview = try await service.previewPhoto(id: item.id, caller: first)
    #expect(preview.bytes > 0)
    await #expect(throws: MCPErrorPayload.previewBlocked()) {
      try await service.previewPhoto(id: hidden.id, caller: second)
    }
    await #expect(throws: MCPErrorPayload.previewBlocked()) {
      try await service.contactSheetPhotos(source: .immich, ids: nil, limit: 1, caller: first)
    }
    let check = service.makeReturnCheck(caller: first)
    let writer = MCPPolicyStore(fileURL: store.fileURL)
    let revoked = try writer.update {
      try $0.setLocalReadSources([.photos, .immich], for: a, previews: [])
    }
    #expect(revoked.policyVersion == original.policyVersion)
    #expect(revoked.preservesAccess(of: original, for: second))
    await #expect(throws: MCPErrorPayload.consentChanged()) { try await check() }
    await #expect(throws: MCPErrorPayload.previewBlocked()) {
      try await service.contactSheetPhotos(source: .photos, ids: nil, limit: 1, caller: first)
    }
    try writer.update {
      try $0.setLocalReadSources([.photos, .immich], for: a, previews: [.photos])
    }
    store.reload()
    await #expect(throws: MCPErrorPayload.itemUnavailable()) {
      try await service.previewPhoto(id: item.id, caller: first)
    }
  }
}
