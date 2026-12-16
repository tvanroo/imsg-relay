import Foundation
import Testing

@testable import PhotosRelayCore
@testable import RelayCore

private actor MockS3Transport: HTTPTransport {
  private var objects: [String: Data] = [:]
  private var multipartBuffers: [String: [Int: Data]] = [:]
  var seenAuthHeaders: [String] = []
  var multipartUploadsCompleted = 0

  func objectData(for key: String) -> Data? {
    objects[key]
  }

  func send(_ request: URLRequest) async throws -> HTTPResponseData {
    if let auth = request.value(forHTTPHeaderField: "Authorization") {
      seenAuthHeaders.append(auth)
    }
    guard let url = request.url else {
      return HTTPResponseData(statusCode: 400)
    }
    let method = (request.httpMethod ?? "GET").uppercased()
    let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
    let queryItems = comps?.queryItems ?? []

    // Extract bucket-relative object key from path "/<bucket>/<key...>"
    let trimmed = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    let parts = trimmed.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
    let key = parts.count > 1 ? String(parts[1]) : ""

    if method == "HEAD" && key.isEmpty {
      return HTTPResponseData(statusCode: 200)
    }

    if method == "GET" && queryItems.contains(where: { $0.name == "list-type" }) {
      let prefix = queryItems.first(where: { $0.name == "prefix" })?.value ?? ""
      let matching = objects.keys.filter { $0.hasPrefix(prefix) }.sorted()
      let xml =
        "<ListBucketResult>"
        + matching.map { "<Contents><Key>\($0)</Key></Contents>" }.joined()
        + "</ListBucketResult>"
      return HTTPResponseData(statusCode: 200, body: Data(xml.utf8))
    }

    if method == "POST" && queryItems.contains(where: { $0.name == "uploads" }) {
      let uid = UUID().uuidString
      multipartBuffers[uid] = [:]
      return HTTPResponseData(
        statusCode: 200,
        body: Data(
          "<InitiateMultipartUploadResult><UploadId>\(uid)</UploadId></InitiateMultipartUploadResult>"
            .utf8)
      )
    }

    if method == "PUT",
      let uid = queryItems.first(where: { $0.name == "uploadId" })?.value,
      let partStr = queryItems.first(where: { $0.name == "partNumber" })?.value,
      let partNum = Int(partStr)
    {
      multipartBuffers[uid, default: [:]][partNum] = request.httpBody ?? Data()
      return HTTPResponseData(statusCode: 200, headers: ["ETag": "\"part-\(partNum)\""])
    }

    if method == "POST", let uid = queryItems.first(where: { $0.name == "uploadId" })?.value {
      let partsMap = multipartBuffers.removeValue(forKey: uid) ?? [:]
      var combined = Data()
      for p in partsMap.keys.sorted() {
        combined.append(partsMap[p] ?? Data())
      }
      objects[key] = combined
      multipartUploadsCompleted += 1
      return HTTPResponseData(
        statusCode: 200,
        body: Data("<CompleteMultipartUploadResult></CompleteMultipartUploadResult>".utf8))
    }

    if method == "PUT" {
      objects[key] = request.httpBody ?? Data()
      return HTTPResponseData(statusCode: 200, headers: ["ETag": "\"put-ok\""])
    }

    if method == "GET" {
      if let data = objects[key] {
        return HTTPResponseData(statusCode: 200, body: data)
      }
      return HTTPResponseData(statusCode: 404)
    }

    return HTTPResponseData(statusCode: 405)
  }
}

private actor MockResticExecutor: CommandExecuting {
  struct SnapshotRecord: Encodable {
    let id: String
    let shortID: String
    let tags: [String]

    private enum CodingKeys: String, CodingKey {
      case id
      case shortID = "short_id"
      case tags
    }
  }

  var snapshots: [SnapshotRecord] = []
  var capturedCommands: [(args: [String], env: [String: String])] = []
  var archivedPayloadsBySnapshot: [String: [String: Data]] = [:]

  func run(executablePath: String, arguments: [String], environment: [String: String]) async throws
    -> CommandOutputData
  {
    capturedCommands.append((arguments, environment))
    guard let sub = arguments.first else {
      return CommandOutputData(terminationStatus: 1)
    }
    switch sub {
    case "snapshots":
      var filtered = snapshots
      if let tagIdx = arguments.firstIndex(of: "--tag"), tagIdx + 1 < arguments.count {
        let tag = arguments[tagIdx + 1]
        filtered = filtered.filter { $0.tags.contains(tag) }
      }
      let data = (try? JSONEncoder().encode(filtered)) ?? Data("[]".utf8)
      return CommandOutputData(terminationStatus: 0, stdout: data)

    case "backup":
      var tags: [String] = []
      for idx in arguments.indices where arguments[idx] == "--tag" && idx + 1 < arguments.count {
        tags.append(arguments[idx + 1])
      }
      let srcPath = arguments.last ?? ""
      let snapID = UUID().uuidString.lowercased()
      var files: [String: Data] = [:]
      if let names = try? FileManager.default.contentsOfDirectory(atPath: srcPath) {
        for name in names {
          let fURL = URL(fileURLWithPath: srcPath).appendingPathComponent(name)
          if let d = try? Data(contentsOf: fURL) {
            files[name] = d
          }
        }
      }
      archivedPayloadsBySnapshot[snapID] = files
      snapshots.append(SnapshotRecord(id: snapID, shortID: String(snapID.prefix(8)), tags: tags))
      return CommandOutputData(
        terminationStatus: 0, stdout: Data("{\"snapshot_id\":\"\(snapID)\"}".utf8))

    case "check":
      return CommandOutputData(terminationStatus: 0)

    case "restore":
      let snapID = arguments.count > 1 ? arguments[1] : ""
      if let targetIdx = arguments.firstIndex(of: "--target"), targetIdx + 1 < arguments.count {
        let targetDir = URL(fileURLWithPath: arguments[targetIdx + 1], isDirectory: true)
        try? FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        for (name, data) in archivedPayloadsBySnapshot[snapID] ?? [:] {
          try? data.write(to: targetDir.appendingPathComponent(name))
        }
      }
      return CommandOutputData(terminationStatus: 0)

    default:
      return CommandOutputData(terminationStatus: 1)
    }
  }
}

@Suite("Phase 4 Secondary Destinations Tests")
struct SecondaryDestinationsTests {
  private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("mac-relay-phase4-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func buildStagedSample(in root: URL, payloadSize: Int = 64) throws -> (
    staged: StagedRevision, manifest: ArchiveManifest
  ) {
    let stageDir = root.appendingPathComponent("staged-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
    let payload = Data(repeating: 0x42, count: payloadSize)
    try payload.write(to: stageDir.appendingPathComponent("original.heic"))
    let sha = DigestUtils.sha256Hex(data: payload)

    let comp = ManifestComponent(
      role: "original_photo",
      filename: "original.heic",
      byteSize: Int64(payload.count),
      sha256: sha
    )
    let manifest = ArchiveManifest(
      assetID: "SEC-ASSET-1/L0/001",
      revisionName: "rev-0001_12345678",
      revisionNumber: 1,
      revisionFingerprint: "12345678abcdef",
      effectiveCreationDate: Date(timeIntervalSince1970: 1_720_000_000),
      mediaType: "image",
      components: [comp]
    )
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    enc.dateEncodingStrategy = .iso8601
    try enc.encode(manifest).write(to: stageDir.appendingPathComponent("manifest.json"))

    let staged = StagedRevision(
      assetID: manifest.assetID,
      revisionName: manifest.revisionName,
      revisionNumber: 1,
      fingerprint: manifest.revisionFingerprint,
      directoryURL: stageDir,
      filenames: ["original.heic", "manifest.json"],
      manifest: manifest
    )
    return (staged, manifest)
  }

  @Test("LocalVolumeDestination enforces volume UUID matching")
  func localVolumeUUIDGuard() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let wrongDrive = LocalVolumeDestination(
      id: "ext-1",
      name: "External APFS",
      rootURL: temp.appendingPathComponent("ExtDrive"),
      expectedVolumeUUID: "EXPECTED-UUID-1111",
      volumeUUIDProvider: { _ in "DIFFERENT-UUID-9999" }
    )
    await #expect(throws: DestinationError.self) {
      _ = try await wrongDrive.checkHealth()
    }

    let matchedDrive = LocalVolumeDestination(
      id: "ext-1",
      name: "External APFS",
      rootURL: temp.appendingPathComponent("ExtDrive"),
      expectedVolumeUUID: "EXPECTED-UUID-1111",
      volumeUUIDProvider: { _ in "expected-uuid-1111" }
    )
    let health = try await matchedDrive.checkHealth()
    #expect(health.isReachable && health.isWritable)
  }

  @Test(
    "S3CompatibleDestination signs SigV4 requests, uses multipart when large, verifies, and restores"
  )
  func s3SigV4MultipartAndRestore() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let transport = MockS3Transport()
    let s3 = S3CompatibleDestination(
      id: "b2-test",
      name: "Backblaze B2",
      endpoint: "https://s3.us-west-004.backblazeb2.example",
      bucket: "family-archive",
      region: "us-west-004",
      prefix: "photos",
      multipartThresholdBytes: 1024 * 1024,
      credentialProvider: StaticS3CredentialProvider(
        S3Credentials(accessKeyID: "AKIA_TEST", secretAccessKey: "SECRET_TEST_KEY")
      ),
      transport: transport
    )

    // Multipart threshold is 1 MiB -> 1.5 MiB triggers multipart upload
    let (staged, _) = try buildStagedSample(in: temp, payloadSize: 1_500_000)
    let outcome1 = try await s3.publishRevision(
      staged,
      relativeAssetDir: "2024/07/2024-07-03_secasset",
      intentID: "i1",
      journal: nil,
      faultInjector: nil
    )
    guard case .published = outcome1 else {
      Issue.record("Expected published outcome")
      return
    }
    #expect(await transport.multipartUploadsCompleted == 1)
    let auths = await transport.seenAuthHeaders
    #expect(auths.allSatisfy { $0.hasPrefix("AWS4-HMAC-SHA256 Credential=AKIA_TEST/") })

    // Re-publish same revision -> idempotent no-op
    let outcome2 = try await s3.publishRevision(
      staged,
      relativeAssetDir: "2024/07/2024-07-03_secasset",
      intentID: "i2",
      journal: nil,
      faultInjector: nil
    )
    #expect(outcome2 == .alreadyPresentIdentical(revisionName: staged.revisionName))

    // List and Restore
    let dirs = try await s3.listAssetDirectories()
    #expect(dirs == ["2024/07/2024-07-03_secasset"])

    let restoreDir = temp.appendingPathComponent("RestoredFromS3")
    try await s3.restoreRevision(
      relativeAssetDir: "2024/07/2024-07-03_secasset",
      revisionName: staged.revisionName,
      to: restoreDir
    )
    #expect(
      FileManager.default.fileExists(
        atPath: restoreDir.appendingPathComponent("original.heic").path))
  }

  @Test(
    "ResticDestination passes password strictly in env (never CLI args), checks idempotency, and restores"
  )
  func resticEnvInjectionAndLifecycle() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let executor = MockResticExecutor()
    let restic = ResticDestination(
      id: "restic-offsite",
      name: "Restic Offsite",
      repository: "s3:https://b2.example/restic-bucket",
      passwordProvider: StaticResticPasswordProvider("super-secret-passphrase"),
      executor: executor
    )

    let (staged, _) = try buildStagedSample(in: temp)
    let out1 = try await restic.publishRevision(
      staged,
      relativeAssetDir: "2024/07/2024-07-03_secasset",
      intentID: "r1",
      journal: nil,
      faultInjector: nil
    )
    guard case .published = out1 else {
      Issue.record("Expected restic published outcome")
      return
    }

    let commands = await executor.capturedCommands
    for cmd in commands {
      #expect(!cmd.args.joined(separator: " ").contains("super-secret-passphrase"))
      #expect(cmd.env["RESTIC_PASSWORD"] == "super-secret-passphrase")
    }

    // Re-publish is idempotent
    let out2 = try await restic.publishRevision(
      staged,
      relativeAssetDir: "2024/07/2024-07-03_secasset",
      intentID: "r2",
      journal: nil,
      faultInjector: nil
    )
    #expect(out2 == .alreadyPresentIdentical(revisionName: staged.revisionName))

    // Restore works cleanly
    let restoredDir = temp.appendingPathComponent("RestoredRestic")
    try await restic.restoreRevision(
      relativeAssetDir: "2024/07/2024-07-03_secasset",
      revisionName: staged.revisionName,
      to: restoredDir
    )
    #expect(
      FileManager.default.fileExists(
        atPath: restoredDir.appendingPathComponent("original.heic").path))
  }

  @Test("Secondary destination failure does not block primary delivery in PhotosRelayPipeline")
  func secondaryFailureIsolatedFromPrimary() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let lib = MockPhotosLibraryProvider()
    let res = PhotosResourceDescriptor(
      resourceID: "r1", kind: .originalPhoto, archivedFilename: "original.heic",
      originalFilename: "IMG_1.HEIC", uti: "public.heic")
    let asset = PhotosAssetDescriptor(
      localIdentifier: "ISO-1/L0/001", creationDate: Date(timeIntervalSince1970: 1_720_000_000),
      mediaType: "image", resources: [res])
    lib.upsertAsset(asset, componentPayloads: ["original.heic": Data("PRIMARY-OK".utf8)])

    let store = try PhotosInventoryStore(path: ":memory:")
    let primary = AtomicFilesystemDestination(
      id: "nas-primary", name: "Primary NAS", rootURL: temp.appendingPathComponent("Primary"))
    let brokenSecondary = LocalVolumeDestination(
      id: "ext-offline", name: "Missing External Drive",
      rootURL: temp.appendingPathComponent("Offline"),
      expectedVolumeUUID: "UUID-MISSING",
      volumeUUIDProvider: { _ in nil }
    )

    let pipeline = PhotosRelayPipeline(
      library: lib,
      inventoryStore: store,
      journal: try PublicationJournal(path: ":memory:"),
      stagingManager: StagingManager(
        rootURL: temp.appendingPathComponent("Staging"),
        minFreeBytes: 1_000_000,
        maxUsageBytes: 100_000_000,
        freeBytesProvider: { _ in 50_000_000_000 }
      ),
      primaryDestination: primary,
      secondaryDestinations: [brokenSecondary],
      config: PhotosPipelineConfig(enabled: true)
    )

    let report = try await pipeline.runPilot()
    #expect(report.revisionsCreated == 1)
    #expect(report.secondaryDeliveriesFailed == 1)
    let rec = try #require(try store.asset(id: asset.localIdentifier))
    #expect(rec.status == .verified)
    #expect(
      try store.isRevisionDelivered(
        assetID: asset.localIdentifier,
        revisionName: try #require(rec.currentRevisionName),
        destinationID: "nas-primary"
      ) == true)
    #expect(
      try store.isRevisionDelivered(
        assetID: asset.localIdentifier,
        revisionName: try #require(rec.currentRevisionName),
        destinationID: "ext-offline"
      ) == false)
  }
}
