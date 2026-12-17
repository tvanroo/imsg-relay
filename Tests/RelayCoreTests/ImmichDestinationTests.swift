import Foundation
import Testing

@testable import PhotosRelayCore
@testable import RelayCore

@Suite("Immich Destination Tests")
struct ImmichDestinationTests {
  private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("mac-relay-immich-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func endpoints() -> [NetworkShareEndpoint] {
    [
      NetworkShareEndpoint(id: "lan", label: "Home LAN", shareURL: "http://192.0.2.10:2283"),
      NetworkShareEndpoint(id: "ts", label: "Tailscale", shareURL: "https://100.64.0.10:2283"),
    ]
  }

  @Test(
    "1. Sticky LAN -> Tailscale URL failover, 5xx failover, offline fail-closed, and 401 failure")
  func stickyURLFailoverAndAuthErrors() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let server = MockImmichServer()
    let dest = ImmichDestination(
      id: "immich-1",
      name: "Immich",
      endpoints: endpoints(),
      credentialProvider: StaticImmichCredentialProvider("test-immich-key"),
      transport: server,
      indexFileURL: temp.appendingPathComponent("idx.json")
    )

    // LAN primary offline -> fails over seamlessly to Tailscale
    await server.setUnavailableHosts(["192.0.2.10"])
    let h1 = try await dest.checkHealth()
    #expect(h1.isReachable == true)
    #expect(await dest.activeEndpointSummary()?.contains("100.64.0.10") == true)

    // Stays sticky on Tailscale even when LAN recovers (no flapping)
    await server.setUnavailableHosts([])
    _ = try await dest.checkHealth()
    #expect(await server.pingHosts == ["100.64.0.10", "100.64.0.10"])

    // HTTP 503 on active Tailscale -> fails over to healthy LAN
    await server.setGateway503Hosts(["100.64.0.10"])
    _ = try await dest.checkHealth()
    #expect(await dest.activeEndpointSummary()?.contains("192.0.2.10") == true)

    // All endpoints unreachable -> fails closed with DestinationError.offline
    await server.setGateway503Hosts([])
    await server.setUnavailableHosts(["192.0.2.10", "100.64.0.10"])
    var offlineThrown = false
    do {
      _ = try await dest.checkHealth()
    } catch let err as DestinationError {
      if case .offline = err { offlineThrown = true }
    }
    #expect(offlineThrown)

    // Unauthorized 401 fails immediately with .httpError and preserves server JSON message
    await server.setUnavailableHosts([])
    await server.setForceUnauthorized(true)
    var authThrown = false
    var authMessage = ""
    do {
      _ = try await dest.checkHealth()
    } catch let err as DestinationError {
      if case .httpError(let code, let message) = err, code == 401 {
        authThrown = true
        authMessage = message
      }
    }
    #expect(authThrown)
    #expect(authMessage.contains("Missing required permission: asset.upload"))
  }

  @Test("3. Server URL normalization handles bare IPs, ports, local hostnames, and HTTPS domains")
  func serverURLNormalization() {
    #expect(ImmichDestination.normalizeServerURL("192.0.2.10") == "http://192.0.2.10:2283")
    #expect(ImmichDestination.normalizeServerURL("100.64.0.10/") == "http://100.64.0.10:2283")
    #expect(ImmichDestination.normalizeServerURL("192.0.2.10:2283") == "http://192.0.2.10:2283")
    #expect(ImmichDestination.normalizeServerURL("192.0.2.10:3001") == "http://192.0.2.10:3001")
    #expect(
      ImmichDestination.normalizeServerURL("photos.example.com:443")
        == "https://photos.example.com:443")
    #expect(
      ImmichDestination.normalizeServerURL("photos.example.com:8443")
        == "https://photos.example.com:8443")
    #expect(ImmichDestination.normalizeServerURL("nas.local") == "http://nas.local:2283")
    #expect(
      ImmichDestination.normalizeServerURL("immich.example.ts.net")
        == "https://immich.example.ts.net")
    #expect(
      ImmichDestination.normalizeServerURL("https://photos.example.com/immich/")
        == "https://photos.example.com/immich")

    let endpoint = ImmichDestination.buildEndpointURL(base: "192.0.2.10", apiPath: "/server/ping")
    #expect(endpoint?.absoluteString == "http://192.0.2.10:2283/api/server/ping")
  }

  @Test("HEICS uploads keep the full sequence and use HEIC for the media and sidecar")
  func sequenceUpload() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }
    let server = MockImmichServer()
    let dest = ImmichDestination(
      id: "test", name: "Test", endpoints: endpoints(),
      credentialProvider: StaticImmichCredentialProvider("test-immich-key"), transport: server,
      indexFileURL: temp.appendingPathComponent("index.json"))
    let header = Data([0, 0, 0, 20]) + Data("ftypmsf1".utf8) + Data(repeating: 0, count: 4)
    let bytes = header + Data("hevcFRAME-ONE-FRAME-TWO".utf8)
    #expect(ImmichDestination.uploadName("IMG.HEICS", data: bytes) == "IMG.heic")
    #expect(ImmichDestination.uploadName("tmp.heics", data: header) == "tmp.heics")
    #expect(
      ImmichDestination.uploadName("tmp.heics", data: header + Data("avif".utf8)) == "tmp.heics")
    #expect(ImmichDestination.uploadName("tmp.mov", data: bytes) == "tmp.mov")
    try bytes.write(to: temp.appendingPathComponent("source.heics"))
    try Data("original sidecar".utf8).write(to: temp.appendingPathComponent("metadata.xmp"))
    let manifest = ArchiveManifest(
      assetID: "A", revisionName: "rev-1", revisionNumber: 1, revisionFingerprint: "fp",
      effectiveCreationDate: Date(), mediaType: "image",
      components: [
        ManifestComponent(
          role: "original_photo", filename: "source.heics",
          byteSize: Int64(bytes.count), sha256: DigestUtils.sha256Hex(data: bytes),
          originalFilename: "tmp.heics")
      ])
    let staged = StagedRevision(
      assetID: "A", revisionName: "rev-1", revisionNumber: 1,
      fingerprint: "fp", directoryURL: temp, filenames: ["source.heics", "metadata.xmp"],
      manifest: manifest)
    _ = try await dest.publishRevision(
      staged, relativeAssetDir: "test", intentID: "1",
      journal: nil, faultInjector: nil)
    let calls = await server.uploadCalls
    #expect(calls.map(\.filename) == ["tmp.heic"])
    let asset = await server.firstAsset()
    #expect(asset?.binaryData == bytes)
    #expect(asset?.sidecarFilename == "tmp.heic.xmp")
    #expect(staged.manifest?.components.first?.originalFilename == "tmp.heics")
  }

  @Test(
    "2. Live Photo linking, SHA-1 dedup, XMP sidecar, Stacks, Albums, Tags, Faces IoU, and Restore")
  func fullUploadWorkflowAndFacesIoU() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let server = MockImmichServer()
    // Pre-seed detected unnamed face #1 on predicted immich-asset-2 (asset-1 is paired video, asset-2 is primary image)
    await server.seedPreexistingMLFace(
      assetID: "immich-asset-2",
      face: ImmichRemoteFace(
        id: "ml-face-1",
        boundingBoxX1: 200,
        boundingBoxY1: 200,
        boundingBoxX2: 400,
        boundingBoxY2: 400,
        imageWidth: 1000,
        imageHeight: 1000,
        person: nil
      )
    )

    let dest = ImmichDestination(
      id: "immich-main",
      name: "Home Immich",
      endpoints: endpoints(),
      features: ImmichSyncFeatureFlags(
        deviceID: "mac-relay-test",
        syncAlbums: true,
        syncStacks: true,
        syncTags: true,
        syncPeopleAndFaces: true
      ),
      credentialProvider: StaticImmichCredentialProvider("test-immich-key"),
      transport: server,
      indexFileURL: temp.appendingPathComponent("idx.json")
    )

    let stage1 = temp.appendingPathComponent("stage1")
    try FileManager.default.createDirectory(at: stage1, withIntermediateDirectories: true)
    let heicBytes = Data("LIVE-HEIC-BYTES".utf8)
    let movBytes = Data("LIVE-MOV-BYTES".utf8)
    let rawBytes = Data("RAW-DNG-BYTES".utf8)
    let xmpBytes = Data("<x:xmpmeta/>".utf8)
    try heicBytes.write(to: stage1.appendingPathComponent("original.heic"))
    try movBytes.write(to: stage1.appendingPathComponent("original_live.mov"))
    try rawBytes.write(to: stage1.appendingPathComponent("alternate.dng"))
    try xmpBytes.write(to: stage1.appendingPathComponent("metadata.xmp"))

    let faces = [
      // Overlaps ml-face-1 closely -> IoU >= 0.30 -> PUT /api/faces/ml-face-1
      FaceRegion(personName: "Alice", centerX: 0.30, centerY: 0.30, width: 0.20, height: 0.20),
      // No ML face here -> POST /api/faces
      FaceRegion(personName: "Bob", centerX: 0.80, centerY: 0.80, width: 0.15, height: 0.15),
    ]
    let comps = [
      ManifestComponent(
        role: "original_photo", filename: "original.heic", byteSize: Int64(heicBytes.count),
        sha256: DigestUtils.sha256Hex(data: heicBytes), originalFilename: "IMG_5643.HEIC"),
      ManifestComponent(
        role: "paired_live_video", filename: "original_live.mov", byteSize: Int64(movBytes.count),
        sha256: DigestUtils.sha256Hex(data: movBytes), originalFilename: "IMG_5643.MOV"),
      ManifestComponent(
        role: "alternate_raw_or_jpeg", filename: "alternate.dng", byteSize: Int64(rawBytes.count),
        sha256: DigestUtils.sha256Hex(data: rawBytes)),
      ManifestComponent(
        role: "metadata_xmp", filename: "metadata.xmp", byteSize: Int64(xmpBytes.count),
        sha256: DigestUtils.sha256Hex(data: xmpBytes)),
    ]
    let manifest1 = ArchiveManifest(
      assetID: "A1/L0/001",
      revisionName: "rev-0001_aaaaaaaa",
      revisionNumber: 1,
      revisionFingerprint: "fp-1",
      effectiveCreationDate: Date(timeIntervalSince1970: 1_710_000_000),
      mediaType: "image",
      caption: "Initial Caption",
      keywords: ["beach", "family"],
      albumNames: ["Pilot"],
      pixelWidth: 1000,
      pixelHeight: 1000,
      isFavorite: true,
      faceRegions: faces,
      components: comps
    )
    let staged1 = StagedRevision(
      assetID: "A1/L0/001",
      revisionName: "rev-0001_aaaaaaaa",
      revisionNumber: 1,
      fingerprint: "fp-1",
      directoryURL: stage1,
      filenames: ["original.heic", "original_live.mov", "alternate.dng", "metadata.xmp"],
      manifest: manifest1
    )

    let settings = temp.appendingPathComponent("settings.json")
    let out1 = try await SourceNotice.$settingsFile.withValue(settings) {
      try await dest.publishRevision(
        staged1,
        relativeAssetDir: "2024/03/2024-03-09_a1",
        intentID: "i1",
        journal: nil,
        faultInjector: nil
      )
    }
    if case .published(let rev, _) = out1 {
      #expect(rev == "rev-0001_aaaaaaaa")
    } else {
      Issue.record("Expected published outcome")
    }

    let uploads = await server.uploadCalls
    #expect(uploads.count == 3)
    #expect(uploads[0].filename == "IMG_5643.MOV")
    #expect(uploads[1].filename == "IMG_5643.HEIC")
    #expect(uploads[1].livePhotoVideoId == "immich-asset-1")
    #expect(uploads.allSatisfy { $0.hasSidecar })
    #expect(uploads[2].filename == "alternate.dng")

    let stacks = await server.stacksCreated
    let albumAdds = await server.albumAssetsAdded["Pilot"]
    let tagCount = await server.tagAssetsAdded.count
    let reassignments = await server.faceReassignments
    let manualCount = await server.manualFacesCreated.count
    #expect(stacks == [["immich-asset-2", "immich-asset-3"]])
    #expect(albumAdds == ["immich-asset-2"])
    #expect(tagCount == 2)
    #expect(reassignments.count == 1)
    #expect(reassignments[0].faceID == "ml-face-1")
    #expect(manualCount == 1)

    // Metadata-only edit (caption changed, same binaries) -> bulk-upload-check deduplicates 0 new uploads!
    var manifest2 = manifest1
    manifest2.revisionName = "rev-0002_bbbbbbbb"
    manifest2.revisionNumber = 2
    manifest2.revisionFingerprint = "fp-2"
    manifest2.caption = "Updated Caption"
    let staged2 = StagedRevision(
      assetID: "A1/L0/001",
      revisionName: "rev-0002_bbbbbbbb",
      revisionNumber: 2,
      fingerprint: "fp-2",
      directoryURL: stage1,
      filenames: ["original.heic", "original_live.mov", "alternate.dng", "metadata.xmp"],
      manifest: manifest2
    )
    _ = try await dest.publishRevision(
      staged2,
      relativeAssetDir: "2024/03/2024-03-09_a1",
      intentID: "i2",
      journal: nil,
      faultInjector: nil
    )
    let uploadCount2 = await server.uploadCalls.count
    let metaUpdates = await server.metadataUpdates
    #expect(uploadCount2 == 3)  // Zero duplicate binary uploads!
    #expect(metaUpdates.last?.description == "Updated Caption")

    // Verify & Restore
    let ver = try await dest.verifyRevision(
      relativeAssetDir: "2024/03/2024-03-09_a1", revisionName: "rev-0002_bbbbbbbb")
    #expect(ver.verified == true)

    let restoreDir = temp.appendingPathComponent("restored")
    try await SourceNotice.$settingsFile.withValue(settings) {
      try await dest.restoreRevision(
        relativeAssetDir: "2024/03/2024-03-09_a1", revisionName: "rev-0002_bbbbbbbb", to: restoreDir
      )
    }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let restored = try decoder.decode(
      ArchiveManifest.self,
      from: Data(contentsOf: restoreDir.appendingPathComponent("manifest.json")))
    #expect(restored.sourceNotice == SourceNotice.Settings().text(for: "immich"))
    #expect(restored.caption == "Updated Caption")
    #expect(restored.components == comps)
    #expect(
      try Data(contentsOf: restoreDir.appendingPathComponent("original.heic")) == heicBytes)
    #expect(
      FileManager.default.fileExists(
        atPath: restoreDir.appendingPathComponent("manifest.json").path))

    // If trashed on server, verifyRevision reports false
    await server.markAssetTrashed("immich-asset-2")
    let verAfterTrash = try await dest.verifyRevision(
      relativeAssetDir: "2024/03/2024-03-09_a1", revisionName: "rev-0002_bbbbbbbb")
    #expect(verAfterTrash.verified == false)
  }
}
