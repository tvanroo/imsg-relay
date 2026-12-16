import Foundation
import Testing

@testable import PhotosRelayCore
@testable import RelayCore

private actor MockImmichServer: HTTPTransport {
  struct StoredAsset {
    let id: String
    let checksum: String?
    var description: String?
    var isFavorite: Bool
    var latitude: Double?
    var longitude: Double?
    var dateTimeOriginal: String?
    var livePhotoVideoId: String?
    var sidecarFilename: String?
    var binaryData: Data
    var isTrashed: Bool = false
  }

  private var unavailableHosts: Set<String> = []
  private var gateway503Hosts: Set<String> = []
  private var forceUnauthorized = false
  private var validAPIKey = "test-immich-key"

  var pingHosts: [String] = []
  var uploadCalls: [(filename: String, livePhotoVideoId: String?, hasSidecar: Bool)] = []
  var metadataUpdates: [(assetID: String, description: String?, isFavorite: Bool?)] = []
  var stacksCreated: [[String]] = []
  var albumAssetsAdded: [String: [String]] = [:]
  var tagAssetsAdded: [String: [String]] = [:]
  var faceReassignments: [(faceID: String, personID: String)] = []
  var manualFacesCreated: [(assetID: String, personID: String, x: Int, y: Int, w: Int, h: Int)] =
    []

  private var assetsByID: [String: StoredAsset] = [:]
  private var assetIDByChecksum: [String: String] = [:]
  private var albumsByID: [String: ImmichRemoteAlbum] = [:]
  private var tagsByName: [String: ImmichRemoteTag] = [:]
  private var peopleByID: [String: ImmichRemotePerson] = [:]
  private var facesByAssetID: [String: [ImmichRemoteFace]] = [:]
  private var nextID = 1

  func firstAsset() -> StoredAsset? { assetsByID.values.first }

  func setUnavailableHosts(_ hosts: Set<String>) {
    unavailableHosts = hosts
  }

  func setGateway503Hosts(_ hosts: Set<String>) {
    gateway503Hosts = hosts
  }

  func setForceUnauthorized(_ flag: Bool) {
    forceUnauthorized = flag
  }

  func seedPreexistingMLFace(assetID: String, face: ImmichRemoteFace) {
    facesByAssetID[assetID, default: []].append(face)
  }

  func markAssetTrashed(_ assetID: String) {
    assetsByID[assetID]?.isTrashed = true
  }

  func send(_ request: URLRequest) async throws -> HTTPResponseData {
    guard let url = request.url, let host = url.host else {
      return HTTPResponseData(statusCode: 400)
    }
    if unavailableHosts.contains(host) {
      throw URLError(.cannotConnectToHost)
    }
    if gateway503Hosts.contains(host) {
      return HTTPResponseData(statusCode: 503, body: Data("Service Unavailable".utf8))
    }
    if forceUnauthorized || request.value(forHTTPHeaderField: "x-api-key") != validAPIKey {
      return HTTPResponseData(
        statusCode: 401,
        body: Data(
          #"{"message":"Missing required permission: asset.upload","error":"Unauthorized"}"#.utf8
        )
      )
    }

    let method = (request.httpMethod ?? "GET").uppercased()
    let path = url.path

    if method == "GET" && path == "/api/server/ping" {
      pingHosts.append(host)
      return HTTPResponseData(statusCode: 200, body: Data(#"{"res":"pong"}"#.utf8))
    }

    if method == "GET" && path == "/api/users/me" {
      return HTTPResponseData(
        statusCode: 200, body: Data(#"{"email":"archiver@example.com","name":"Archiver"}"#.utf8))
    }

    if method == "POST" && path == "/api/assets/bulk-upload-check" {
      let json =
        try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      let items = json?["assets"] as? [[String: Any]] ?? []
      var results: [[String: Any]] = []
      for item in items {
        let cid = item["id"] as? String ?? ""
        let csum = item["checksum"] as? String ?? ""
        if let existing = assetIDByChecksum[csum] {
          results.append([
            "id": cid, "action": "reject", "reason": "duplicate", "assetId": existing,
          ])
        } else {
          results.append(["id": cid, "action": "accept"])
        }
      }
      let out = try JSONSerialization.data(withJSONObject: ["results": results])
      return HTTPResponseData(statusCode: 200, body: out)
    }

    if method == "POST" && path == "/api/assets" {
      let body = request.httpBody ?? Data()
      let (filename, liveID, mediaData, sidecarName) = parseMultipartAsset(
        body: body, contentType: request.value(forHTTPHeaderField: "Content-Type") ?? "")
      let id = "immich-asset-\(nextID)"
      nextID += 1
      let csum = DigestUtils.sha1Base64(data: mediaData)
      assetIDByChecksum[csum] = id
      assetsByID[id] = StoredAsset(
        id: id,
        checksum: csum,
        isFavorite: false,
        livePhotoVideoId: liveID,
        sidecarFilename: sidecarName,
        binaryData: mediaData
      )
      uploadCalls.append(
        (filename: filename, livePhotoVideoId: liveID, hasSidecar: sidecarName != nil))
      let out = try JSONSerialization.data(withJSONObject: ["id": id, "status": "created"])
      return HTTPResponseData(statusCode: 201, body: out)
    }

    if method == "PUT" && path.hasPrefix("/api/assets/") {
      let id = String(path.dropFirst("/api/assets/".count))
      guard assetsByID[id] != nil else { return HTTPResponseData(statusCode: 404) }
      let json =
        try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      let desc = json?["description"] as? String
      let fav = json?["isFavorite"] as? Bool
      assetsByID[id]?.description = desc
      if let fav { assetsByID[id]?.isFavorite = fav }
      assetsByID[id]?.latitude = json?["latitude"] as? Double
      assetsByID[id]?.longitude = json?["longitude"] as? Double
      assetsByID[id]?.dateTimeOriginal = json?["dateTimeOriginal"] as? String
      metadataUpdates.append((assetID: id, description: desc, isFavorite: fav))
      return HTTPResponseData(statusCode: 200, body: Data(#"{"id":"\#(id)"}"#.utf8))
    }

    if method == "GET" && path.hasPrefix("/api/assets/") && path.hasSuffix("/original") {
      let trimmed = path.dropFirst("/api/assets/".count).dropLast("/original".count)
      guard let asset = assetsByID[String(trimmed)] else {
        return HTTPResponseData(statusCode: 404)
      }
      return HTTPResponseData(statusCode: 200, body: asset.binaryData)
    }

    if method == "GET" && path.hasPrefix("/api/assets/") {
      let id = String(path.dropFirst("/api/assets/".count))
      guard let asset = assetsByID[id] else { return HTTPResponseData(statusCode: 404) }
      let out = try JSONSerialization.data(withJSONObject: [
        "id": asset.id, "isTrashed": asset.isTrashed,
      ])
      return HTTPResponseData(statusCode: 200, body: out)
    }

    if method == "POST" && path == "/api/stacks" {
      let json =
        try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      let ids = json?["assetIds"] as? [String] ?? []
      stacksCreated.append(ids)
      return HTTPResponseData(statusCode: 201, body: Data(#"{"id":"stack-1"}"#.utf8))
    }

    if method == "GET" && path == "/api/albums" {
      let data = try JSONEncoder().encode(Array(albumsByID.values))
      return HTTPResponseData(statusCode: 200, body: data)
    }

    if method == "POST" && path == "/api/albums" {
      let json =
        try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      let name = json?["albumName"] as? String ?? "Album"
      let ids = json?["assetIds"] as? [String] ?? []
      let id = "alb-\(nextID)"
      nextID += 1
      albumsByID[id] = ImmichRemoteAlbum(
        id: id, albumName: name, assetCount: ids.count, assets: nil)
      albumAssetsAdded[name, default: []].append(contentsOf: ids)
      let data = try JSONEncoder().encode(albumsByID[id]!)
      return HTTPResponseData(statusCode: 201, body: data)
    }

    if method == "PUT" && path.hasPrefix("/api/albums/") && path.hasSuffix("/assets") {
      let id = String(path.dropFirst("/api/albums/".count).dropLast("/assets".count))
      let json =
        try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      let ids = json?["ids"] as? [String] ?? []
      if let alb = albumsByID[id] {
        albumAssetsAdded[alb.albumName, default: []].append(contentsOf: ids)
      }
      return HTTPResponseData(statusCode: 200, body: Data("[]".utf8))
    }

    if method == "GET" && path == "/api/tags" {
      let data = try JSONEncoder().encode(Array(tagsByName.values))
      return HTTPResponseData(statusCode: 200, body: data)
    }

    if method == "POST" && path == "/api/tags" {
      let json =
        try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      let name = json?["name"] as? String ?? "tag"
      let id = "tag-\(nextID)"
      nextID += 1
      let tag = ImmichRemoteTag(id: id, name: name, value: name)
      tagsByName[name.lowercased()] = tag
      return HTTPResponseData(statusCode: 201, body: try JSONEncoder().encode(tag))
    }

    if method == "PUT" && path.hasPrefix("/api/tags/") && path.hasSuffix("/assets") {
      let id = String(path.dropFirst("/api/tags/".count).dropLast("/assets".count))
      let json =
        try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      let ids = json?["ids"] as? [String] ?? []
      tagAssetsAdded[id, default: []].append(contentsOf: ids)
      return HTTPResponseData(statusCode: 200, body: Data("[]".utf8))
    }

    if method == "GET" && path == "/api/people" {
      let out = try JSONEncoder().encode(["people": Array(peopleByID.values)])
      return HTTPResponseData(statusCode: 200, body: out)
    }

    if method == "POST" && path == "/api/people" {
      let json =
        try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      let name = json?["name"] as? String ?? "Unknown"
      let id = "person-\(nextID)"
      nextID += 1
      let person = ImmichRemotePerson(id: id, name: name)
      peopleByID[id] = person
      return HTTPResponseData(statusCode: 201, body: try JSONEncoder().encode(person))
    }

    if method == "GET" && path == "/api/faces" {
      let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
      let assetID = comps?.queryItems?.first(where: { $0.name == "id" })?.value ?? ""
      let faces = facesByAssetID[assetID] ?? []
      return HTTPResponseData(statusCode: 200, body: try JSONEncoder().encode(faces))
    }

    if method == "PUT" && path.hasPrefix("/api/faces/") {
      let faceID = String(path.dropFirst("/api/faces/".count))
      let json =
        try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      let personID = json?["id"] as? String ?? ""
      faceReassignments.append((faceID: faceID, personID: personID))
      return HTTPResponseData(statusCode: 200, body: Data("{}".utf8))
    }

    if method == "POST" && path == "/api/faces" {
      let json =
        try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      manualFacesCreated.append(
        (
          assetID: json?["assetId"] as? String ?? "",
          personID: json?["personId"] as? String ?? "",
          x: json?["x"] as? Int ?? 0,
          y: json?["y"] as? Int ?? 0,
          w: json?["width"] as? Int ?? 0,
          h: json?["height"] as? Int ?? 0
        ))
      return HTTPResponseData(statusCode: 201, body: Data("{}".utf8))
    }

    return HTTPResponseData(statusCode: 404)
  }

  private func parseMultipartAsset(body: Data, contentType: String) -> (
    filename: String, livePhotoVideoId: String?, mediaData: Data, sidecarFilename: String?
  ) {
    let raw = String(decoding: body, as: UTF8.self)
    var filename = "asset.bin"
    var liveID: String?
    var sidecarName: String?

    if let r = raw.range(of: "name=\"assetData\"; filename=\""),
      let end = raw[r.upperBound...].range(of: "\"")
    {
      filename = String(raw[r.upperBound..<end.lowerBound])
    }
    if let r = raw.range(of: "name=\"sidecarData\"; filename=\""),
      let end = raw[r.upperBound...].range(of: "\"")
    {
      sidecarName = String(raw[r.upperBound..<end.lowerBound])
    }
    if let r = raw.range(of: "name=\"livePhotoVideoId\"\r\n\r\n"),
      let end = raw[r.upperBound...].range(of: "\r\n")
    {
      liveID = String(raw[r.upperBound..<end.lowerBound])
    }

    // Extract first assetData binary payload roughly between header and next boundary
    var extracted = Data(filename.utf8)
    if let markerRange = body.range(of: Data("name=\"assetData\"; filename=\"".utf8)),
      let hdrEnd = body.range(
        of: Data("\r\n\r\n".utf8), in: markerRange.upperBound..<body.endIndex),
      let nextBoundary = body.range(
        of: Data("\r\n------MacRelayImmich".utf8), in: hdrEnd.upperBound..<body.endIndex)
    {
      extracted = body[hdrEnd.upperBound..<nextBoundary.lowerBound]
    }
    return (filename, liveID, extracted, sidecarName)
  }
}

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

    let out1 = try await dest.publishRevision(
      staged1,
      relativeAssetDir: "2024/03/2024-03-09_a1",
      intentID: "i1",
      journal: nil,
      faultInjector: nil
    )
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
    #expect(uploads[1].hasSidecar == true)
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
    try await dest.restoreRevision(
      relativeAssetDir: "2024/03/2024-03-09_a1", revisionName: "rev-0002_bbbbbbbb", to: restoreDir)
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
