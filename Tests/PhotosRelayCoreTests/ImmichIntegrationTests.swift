import Foundation
import SQLite
import Testing

@testable import PhotosRelayCore
@testable import RelayCore

private final class MockPhotosWriter: PhotosLibraryWriting, @unchecked Sendable {
  private let lock = NSLock()
  private let library: MockPhotosLibraryProvider
  var importedFiles: [(filename: String, creationDate: Date?, isFavorite: Bool, albums: [String])] =
    []
  var metadataEdits: [(localID: String, isFavorite: Bool?, lat: Double?, lon: Double?)] = []
  var albumAdditions: [(localID: String, album: String)] = []
  private var nextSeq = 1

  init(library: MockPhotosLibraryProvider) {
    self.library = library
  }

  func importMediaFile(
    _ fileURL: URL,
    isVideo: Bool,
    creationDate: Date?,
    latitude: Double?,
    longitude: Double?,
    isFavorite: Bool,
    albumNames: [String]
  ) async throws -> String {
    let bytes = try Data(contentsOf: fileURL)
    let id = lock.withLock { () -> String in
      let idx = nextSeq
      nextSeq += 1
      importedFiles.append((fileURL.lastPathComponent, creationDate, isFavorite, albumNames))
      return "IMPORTED-\(idx)/L0/001"
    }
    let desc = PhotosAssetDescriptor(
      localIdentifier: id,
      creationDate: creationDate ?? Date(),
      mediaType: isVideo ? "video" : "image",
      isFavorite: isFavorite,
      latitude: latitude,
      longitude: longitude,
      albumNames: albumNames,
      resources: [
        PhotosResourceDescriptor(
          resourceID: "imp-\(id)",
          kind: isVideo ? .originalVideo : .originalPhoto,
          archivedFilename: fileURL.lastPathComponent,
          originalFilename: fileURL.lastPathComponent,
          uti: isVideo ? "public.movie" : "public.jpeg"
        )
      ]
    )
    library.upsertAsset(desc, componentPayloads: [fileURL.lastPathComponent: bytes])
    return id
  }

  func updateAssetMetadata(
    localIdentifier: String,
    isFavorite: Bool?,
    creationDate: Date?,
    latitude: Double?,
    longitude: Double?
  ) async throws {
    lock.withLock {
      metadataEdits.append((localIdentifier, isFavorite, latitude, longitude))
    }
  }

  func addAsset(localIdentifier: String, toAlbumNamed albumName: String) async throws {
    lock.withLock {
      albumAdditions.append((localIdentifier, albumName))
    }
  }
}

private actor PipelineMockImmichHTTP: HTTPTransport {
  var uploadedCount = 0
  var remoteExtraAssets: [ImmichRemoteAsset] = []
  var remoteAlbums: [ImmichRemoteAlbum] = []
  private var binaryByID: [String: Data] = [:]
  private var checksumToID: [String: String] = [:]
  private var seq = 1

  func addExternalRemoteAsset(
    id: String,
    filename: String,
    bytes: Data,
    albumName: String?,
    isFavorite: Bool = true
  ) {
    let asset = ImmichRemoteAsset(
      id: id,
      deviceAssetId: "web-upload-\(id)",
      originalFileName: filename,
      checksum: DigestUtils.sha1Base64(data: bytes),
      fileCreatedAt: "2026-05-01T12:00:00.000Z",
      fileModifiedAt: "2026-05-01T12:00:00.000Z",
      updatedAt: "2026-05-01T12:00:00.000Z",
      isFavorite: isFavorite,
      isTrashed: false,
      type: "IMAGE",
      exifInfo: ImmichRemoteExif(
        description: "Uploaded via Immich web",
        latitude: 47.6062,
        longitude: -122.3321,
        dateTimeOriginal: "2026-05-01T12:00:00.000Z",
        exifImageWidth: 800,
        exifImageHeight: 600
      )
    )
    binaryByID[id] = bytes
    checksumToID[DigestUtils.sha1Base64(data: bytes)] = id
    remoteExtraAssets.append(asset)
    if let albumName {
      remoteAlbums.append(
        ImmichRemoteAlbum(id: "rem-alb-1", albumName: albumName, assetCount: 1, assets: [asset]))
    }
  }

  func send(_ request: URLRequest) async throws -> HTTPResponseData {
    let method = (request.httpMethod ?? "GET").uppercased()
    let path = request.url?.path ?? ""

    if method == "GET" && path == "/api/server/ping" {
      return HTTPResponseData(statusCode: 200, body: Data(#"{"res":"pong"}"#.utf8))
    }
    if method == "GET" && path == "/api/users/me" {
      return HTTPResponseData(statusCode: 200, body: Data(#"{"email":"me@example.com"}"#.utf8))
    }
    if method == "POST" && path == "/api/assets/bulk-upload-check" {
      let json =
        try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      let items = json?["assets"] as? [[String: Any]] ?? []
      let results: [[String: Any]] = items.map { item in
        let cid = item["id"] as? String ?? ""
        let csum = item["checksum"] as? String ?? ""
        if let existing = checksumToID[csum] {
          return ["id": cid, "action": "reject", "assetId": existing]
        }
        return ["id": cid, "action": "accept"]
      }
      return HTTPResponseData(
        statusCode: 200, body: try JSONSerialization.data(withJSONObject: ["results": results]))
    }
    if method == "POST" && path == "/api/assets" {
      uploadedCount += 1
      let id = "imm-\(seq)"
      seq += 1
      let body = request.httpBody ?? Data()
      if let marker = body.range(of: Data("name=\"assetData\"; filename=\"".utf8)),
        let hdrEnd = body.range(of: Data("\r\n\r\n".utf8), in: marker.upperBound..<body.endIndex),
        let next = body.range(
          of: Data("\r\n------MacRelayImmich".utf8), in: hdrEnd.upperBound..<body.endIndex)
      {
        let payload = body[hdrEnd.upperBound..<next.lowerBound]
        binaryByID[id] = payload
        checksumToID[DigestUtils.sha1Base64(data: payload)] = id
      }
      return HTTPResponseData(
        statusCode: 201, body: Data(#"{"id":"\#(id)","status":"created"}"#.utf8))
    }
    if method == "PUT" && path.hasPrefix("/api/assets/") {
      return HTTPResponseData(statusCode: 200, body: Data("{}".utf8))
    }
    if method == "GET" && path.hasPrefix("/api/assets/") && path.hasSuffix("/original") {
      let id = String(path.dropFirst("/api/assets/".count).dropLast("/original".count))
      guard let data = binaryByID[id] else { return HTTPResponseData(statusCode: 404) }
      return HTTPResponseData(statusCode: 200, body: data)
    }
    if method == "GET" && path.hasPrefix("/api/assets/") {
      let id = String(path.dropFirst("/api/assets/".count))
      guard binaryByID[id] != nil else { return HTTPResponseData(statusCode: 404) }
      return HTTPResponseData(
        statusCode: 200, body: Data(#"{"id":"\#(id)","isTrashed":false}"#.utf8))
    }
    if method == "POST" && path == "/api/search/metadata" {
      let itemsData = try JSONEncoder().encode(remoteExtraAssets)
      let itemsJSON = try JSONSerialization.jsonObject(with: itemsData)
      let resp = try JSONSerialization.data(withJSONObject: ["assets": ["items": itemsJSON]])
      return HTTPResponseData(statusCode: 200, body: resp)
    }
    if method == "GET" && path == "/api/albums" {
      return HTTPResponseData(statusCode: 200, body: try JSONEncoder().encode(remoteAlbums))
    }
    if method == "POST" && path == "/api/albums" {
      let json =
        try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      let name = json?["albumName"] as? String ?? "Album"
      let id = "alb-\(seq)"
      seq += 1
      let created = ImmichRemoteAlbum(id: id, albumName: name, assetCount: 1, assets: nil)
      remoteAlbums.append(created)
      return HTTPResponseData(statusCode: 201, body: try JSONEncoder().encode(created))
    }
    if method == "PUT" && path.hasPrefix("/api/albums/") && path.hasSuffix("/assets") {
      return HTTPResponseData(statusCode: 200, body: Data("[]".utf8))
    }
    if method == "GET" && path.hasPrefix("/api/albums/") {
      let id = String(path.dropFirst("/api/albums/".count))
      if let alb = remoteAlbums.first(where: { $0.id == id }) {
        return HTTPResponseData(statusCode: 200, body: try JSONEncoder().encode(alb))
      }
      return HTTPResponseData(statusCode: 404)
    }
    if method == "GET" && path == "/api/people" {
      return HTTPResponseData(statusCode: 200, body: Data(#"{"people":[]}"#.utf8))
    }
    if method == "POST" && path == "/api/people" {
      return HTTPResponseData(statusCode: 201, body: Data(#"{"id":"p-1","name":"Person"}"#.utf8))
    }
    if method == "GET" && path == "/api/faces" {
      return HTTPResponseData(statusCode: 200, body: Data("[]".utf8))
    }
    return HTTPResponseData(statusCode: 200, body: Data("[]".utf8))
  }
}

@Suite("Immich Integration & Two-Way Sync Tests")
struct ImmichIntegrationTests {
  private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("mac-relay-immich-int-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  @Test(
    "1. LivePhotosSQLiteEnricher extracts ZPERSON + ZDETECTEDFACE (top-left Y flip) and SidecarWriter writes MWG-RS"
  )
  func sqliteFacesAndXMP() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let dbPath = temp.appendingPathComponent("Photos.sqlite").path
    let db = try Connection(dbPath)
    try db.execute(
      """
      CREATE TABLE ZASSET (Z_PK INTEGER PRIMARY KEY, ZUUID TEXT, ZADDITIONALATTRIBUTES INTEGER);
      CREATE TABLE ZADDITIONALASSETATTRIBUTES (Z_PK INTEGER PRIMARY KEY, ZTITLE TEXT, ZASSETDESCRIPTION INTEGER);
      CREATE TABLE ZASSETDESCRIPTION (Z_PK INTEGER PRIMARY KEY, ZLONGDESCRIPTION TEXT);
      CREATE TABLE ZPERSON (Z_PK INTEGER PRIMARY KEY, ZFULLNAME TEXT, ZPERSONUUID TEXT);
      CREATE TABLE ZDETECTEDFACE (
        Z_PK INTEGER PRIMARY KEY,
        ZASSETFORFACE INTEGER,
        ZPERSONFORFACE INTEGER,
        ZCENTERX REAL,
        ZCENTERY REAL,
        ZSIZE REAL,
        ZSOURCEWIDTH INTEGER,
        ZSOURCEHEIGHT INTEGER,
        ZHIDDEN INTEGER
      );
      INSERT INTO ZASSETDESCRIPTION VALUES (1, 'At the park');
      INSERT INTO ZADDITIONALASSETATTRIBUTES VALUES (10, 'Park Day', 1);
      INSERT INTO ZASSET VALUES (100, 'AAAAAAAA-1111-2222-3333-444444444444', 10);
      INSERT INTO ZPERSON VALUES (5, 'Charlie', 'person-uuid-charlie');
      -- Bottom-left centerY = 0.25 -> top-left Y should become 0.75
      INSERT INTO ZDETECTEDFACE VALUES (50, 100, 5, 0.40, 0.25, 0.20, 2000, 1000, 0);
      """)

    let enricher = LivePhotosSQLiteEnricher(databasePath: dbPath)
    let (records, status) = await enricher.metadataByUUID(for: [
      "aaaaaaaa-1111-2222-3333-444444444444"
    ])
    #expect(status == .enriched)
    let rec = try #require(records["AAAAAAAA-1111-2222-3333-444444444444"])
    #expect(rec.caption == "At the park")
    #expect(rec.title == "Park Day")
    #expect(rec.faceRegions.count == 1)
    #expect(rec.faceRegions[0].personName == "Charlie")
    #expect(abs(rec.faceRegions[0].centerX - 0.40) < 0.001)
    #expect(abs(rec.faceRegions[0].centerY - 0.75) < 0.001)

    let desc = PhotosAssetDescriptor(
      localIdentifier: "AAAAAAAA-1111-2222-3333-444444444444/L0/001",
      creationDate: Date(timeIntervalSince1970: 1_710_000_000),
      mediaType: "image",
      pixelWidth: 2000,
      pixelHeight: 1000,
      caption: rec.caption,
      title: rec.title,
      faceRegions: rec.faceRegions,
      resources: []
    )
    let xmpText = SidecarWriter.renderXMP(for: desc)
    #expect(xmpText.contains("<mwg-rs:Regions"))
    #expect(xmpText.contains("<mwg-rs:Name>Charlie</mwg-rs:Name>"))
    let parsed = try XMPReader.parse(data: Data(xmpText.utf8))
    #expect(parsed.faceNames == ["Charlie"])
  }

  @Test(
    "2. End-to-end PhotosRelayPipeline + TwoWaySync imports remote Immich photo without ping-pong loop"
  )
  func pipelinePrimaryImmichAndTwoWayNoLoop() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let http = PipelineMockImmichHTTP()
    let immichDest = ImmichDestination(
      id: "immich-primary",
      name: "Immich Primary",
      endpoints: [NetworkShareEndpoint(label: "LAN", shareURL: "http://192.0.2.10:2283")],
      credentialProvider: StaticImmichCredentialProvider("secret"),
      transport: http,
      indexFileURL: temp.appendingPathComponent("immich-idx.json")
    )

    let lib = MockPhotosLibraryProvider()
    let localAsset = PhotosAssetDescriptor(
      localIdentifier: "LOCAL-1/L0/001",
      creationDate: Date(timeIntervalSince1970: 1_710_000_000),
      mediaType: "image",
      albumNames: ["Pilot"],
      resources: [
        PhotosResourceDescriptor(
          resourceID: "r1", kind: .originalPhoto, archivedFilename: "original.jpg",
          originalFilename: "IMG_1.JPG", uti: "public.jpeg")
      ]
    )
    lib.upsertAsset(localAsset, componentPayloads: ["original.jpg": Data("LOCAL-BYTES-1".utf8)])

    let store = try PhotosInventoryStore(path: ":memory:")
    let journal = try PublicationJournal(path: ":memory:")
    let staging = StagingManager(
      rootURL: temp.appendingPathComponent("Staging"),
      minFreeBytes: 1_000_000,
      maxUsageBytes: 100_000_000,
      freeBytesProvider: { _ in 50_000_000_000 }
    )

    let pipeline = PhotosRelayPipeline(
      library: lib,
      inventoryStore: store,
      journal: journal,
      stagingManager: staging,
      primaryDestination: immichDest,
      config: PhotosPipelineConfig(enabled: true, pilotAlbumName: "Pilot")
    )

    // Pass 1 into Immich Direct API
    let r1 = try await pipeline.runPilot()
    let uploaded1 = await http.uploadedCount
    #expect(r1.revisionsCreated == 1)
    #expect(uploaded1 == 1)

    // Re-run is idempotent
    let r2 = try await pipeline.runPilot()
    #expect(r2.revisionsCreated == 0)
    #expect(r2.skippedIdentical == 1)

    // Add an external asset uploaded via Immich Web UI
    let externalBytes = Data("IMMICH-WEB-PHOTO".utf8)
    await http.addExternalRemoteAsset(
      id: "remote-web-99",
      filename: "DSLR_99.JPG",
      bytes: externalBytes,
      albumName: "FromCamera",
      isFavorite: true
    )

    let writer = MockPhotosWriter(library: lib)

    // Disabled 2-way options -> no-op
    let disabledEngine = ImmichTwoWaySyncEngine(
      destination: immichDest,
      library: lib,
      writer: writer,
      inventoryStore: store,
      stagingManager: staging,
      options: ImmichTwoWaySyncOptions()
    )
    let noopRep = try await disabledEngine.runSync()
    #expect(noopRep.importedAssets == 0)
    #expect(writer.importedFiles.isEmpty)

    // Enabled 2-way import + metadata sync
    let activeEngine = ImmichTwoWaySyncEngine(
      destination: immichDest,
      library: lib,
      writer: writer,
      inventoryStore: store,
      stagingManager: staging,
      options: ImmichTwoWaySyncOptions(
        importNewAssets: true,
        syncFavorites: true,
        syncAlbums: true,
        syncDatesAndLocations: true
      )
    )
    let syncRep = try await SourceNotice.$settingsFile.withValue(
      temp.appendingPathComponent("settings.json")
    ) {
      try await activeEngine.runSync()
    }
    #expect(syncRep.importedAssets == 1)
    #expect(writer.importedFiles.count == 1)
    #expect(writer.importedFiles[0].filename == "DSLR_99.JPG")
    let imported = await immichDest.indexedAsset(forImmichID: "remote-web-99")
    let receipt = try #require(imported?.manifest)
    #expect(receipt.sourceNotice == SourceNotice.Settings().text(for: "immich"))
    #expect(receipt.caption == nil)
    #expect(receipt.components.first?.sha256 == DigestUtils.sha256Hex(data: externalBytes))

    // Re-running Apple Photos pipeline must NOT ping-pong the newly imported asset back to Immich!
    let r3 = try await pipeline.runBoundedBackfill(batchSize: 50)
    let uploadedAfter = await http.uploadedCount
    #expect(r3.revisionsCreated == 0)
    #expect(uploadedAfter == 1)

    // Re-running 2-way sync must NOT double-import it!
    let syncRep2 = try await activeEngine.runSync()
    #expect(syncRep2.importedAssets == 0)
    #expect(writer.importedFiles.count == 1)

    // A second server can contain an onward copy with an unrelated remote ID.
    let otherHTTP = PipelineMockImmichHTTP()
    await otherHTTP.addExternalRemoteAsset(
      id: "unrelated-id", filename: "RENAMED.JPG", bytes: externalBytes, albumName: nil)
    let other = ImmichDestination(
      id: "other", name: "Other",
      endpoints: [NetworkShareEndpoint(label: "Other", shareURL: "https://example.org")],
      credentialProvider: StaticImmichCredentialProvider("synthetic"), transport: otherHTTP,
      indexFileURL: temp.appendingPathComponent("other.json"))
    let otherEngine = ImmichTwoWaySyncEngine(
      destination: other, library: lib, writer: writer, inventoryStore: store,
      stagingManager: staging, options: ImmichTwoWaySyncOptions(importNewAssets: true))
    let repeated = try await otherEngine.runSync()
    #expect(repeated.importedAssets == 0)
    #expect(repeated.skippedAlreadyIndexed == 1)
    #expect(writer.importedFiles.count == 1)
  }
}
