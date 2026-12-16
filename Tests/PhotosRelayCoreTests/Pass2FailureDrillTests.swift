import Foundation
import Testing

@testable import PhotosRelayCore
@testable import RelayCore

@Suite("Pass 2 Failure Drill Tests")
struct Pass2FailureDrillTests {
  func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("mac-relay-pass2-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func sampleAsset(
    id: String = "AAAAAAAA-1111-2222-3333-444444444444/L0/001",
    resources: [PhotosResourceDescriptor]? = nil
  ) -> (PhotosAssetDescriptor, [String: Data]) {
    let res =
      resources ?? [
        PhotosResourceDescriptor(
          resourceID: "r1", kind: .originalPhoto, archivedFilename: "original.heic",
          originalFilename: "IMG_1001.HEIC", uti: "public.heic")
      ]
    let desc = PhotosAssetDescriptor(
      localIdentifier: id,
      creationDate: Date(timeIntervalSince1970: 1_710_000_000),
      mediaType: "image",
      albumNames: ["Drill"],
      resources: res
    )
    var payloads: [String: Data] = [:]
    for r in res {
      payloads[r.archivedFilename] = Data("DATA-\(r.archivedFilename)".utf8)
    }
    return (desc, payloads)
  }

  @Test("Drill 1: SMB disconnect mid-copy retries cleanly & unmounted local stub is refused")
  func smbDisconnectAndStubProtection() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let archiveRoot = temp.appendingPathComponent("SMBShare")
    let stagingRoot = temp.appendingPathComponent("Staging")
    let fi = FaultInjector(failSMBMidCopyCount: 1)

    let lib = MockPhotosLibraryProvider(faultInjector: fi)
    let (asset, payloads) = sampleAsset()
    lib.upsertAsset(asset, componentPayloads: payloads)

    let store = try PhotosInventoryStore(path: ":memory:")
    let journal = try PublicationJournal(path: ":memory:")
    let staging = StagingManager(
      rootURL: stagingRoot,
      minFreeBytes: 1_000_000,
      maxUsageBytes: 100_000_000,
      freeBytesProvider: { _ in 50_000_000_000 }
    )

    let dest = AtomicFilesystemDestination(
      id: "smb-nas",
      name: "NAS SMB",
      rootURL: archiveRoot,
      requireNetworkFilesystem: false,
      faultInjector: fi
    )

    let pipeline = PhotosRelayPipeline(
      library: lib,
      inventoryStore: store,
      journal: journal,
      stagingManager: staging,
      primaryDestination: dest,
      config: PhotosPipelineConfig(enabled: true),
      faultInjector: fi,
      retryDelaySeconds: 0.01
    )

    // 1 mid-copy drop automatically recovers cleanly on retry without orphaned rev
    let report = try await pipeline.runPilot()
    #expect(report.revisionsCreated == 1)
    let rec = try #require(try store.asset(id: asset.localIdentifier))
    #expect(rec.status == .verified)

    // Unmounted /Volumes stub check when requireNetworkFilesystem = true
    let strictStub = AtomicFilesystemDestination(
      id: "smb-strict",
      name: "Strict SMB",
      rootURL: archiveRoot,
      requireNetworkFilesystem: true,
      filesystemTypeProvider: { _ in "apfs" }
    )
    await #expect(throws: DestinationError.self) {
      _ = try await strictStub.checkHealth()
    }
  }

  @Test(
    "Drill 2 & 3: Pre-publish and Post-publish crash recovery yield single verified revision without duplicates"
  )
  func preAndPostPublishCrashRecovery() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let archiveRoot = temp.appendingPathComponent("Archive")
    let stagingRoot = temp.appendingPathComponent("Staging")
    let dbURL = temp.appendingPathComponent("photos.sqlite")
    let journalURL = temp.appendingPathComponent("journal.sqlite")

    let fi = FaultInjector(crashBeforePublish: true)
    let lib = MockPhotosLibraryProvider(faultInjector: fi)
    let (a1, p1) = sampleAsset(id: "BBBBBBBB-1111-2222-3333-444444444444/L0/001")
    lib.upsertAsset(a1, componentPayloads: p1)

    let staging = StagingManager(
      rootURL: stagingRoot,
      minFreeBytes: 1_000_000,
      maxUsageBytes: 100_000_000,
      freeBytesProvider: { _ in 50_000_000_000 }
    )

    // Run 1: Crash just BEFORE atomic rename
    do {
      let store1 = try PhotosInventoryStore(path: dbURL.path)
      let journal1 = try PublicationJournal(path: journalURL.path)
      let dest1 = AtomicFilesystemDestination(
        id: "nas", name: "NAS", rootURL: archiveRoot, faultInjector: fi)
      let pipe1 = PhotosRelayPipeline(
        library: lib, inventoryStore: store1, journal: journal1,
        stagingManager: staging, primaryDestination: dest1,
        config: PhotosPipelineConfig(enabled: true), faultInjector: fi
      )
      await #expect(throws: SimulatedFaultError.self) {
        _ = try await pipe1.runPilot()
      }
      // Confirm no latest.json yet
      #expect(
        try await dest1.readLatestPointer(relativeAssetDir: a1.relativeArchiveDirectory) == nil)
    }

    // Restart after pre-publish crash -> now enable Post-publish crash before DB commit!
    await fi.setCrashAfterPublishBeforeCommit(true)
    do {
      let store2 = try PhotosInventoryStore(path: dbURL.path)
      let journal2 = try PublicationJournal(path: journalURL.path)
      let dest2 = AtomicFilesystemDestination(
        id: "nas", name: "NAS", rootURL: archiveRoot, faultInjector: fi)
      let pipe2 = PhotosRelayPipeline(
        library: lib, inventoryStore: store2, journal: journal2,
        stagingManager: staging, primaryDestination: dest2,
        config: PhotosPipelineConfig(enabled: true), faultInjector: fi
      )
      await #expect(throws: SimulatedFaultError.self) {
        _ = try await pipe2.runPilot()
      }
      // Orphaned .tmp cleaned; latest.json IS published on destination, though DB still hasn't committed!
      let latest = try await dest2.readLatestPointer(relativeAssetDir: a1.relativeArchiveDirectory)
      #expect(latest != nil)
      let preRestartRec = try store2.asset(id: a1.localIdentifier)
      #expect(preRestartRec?.status != .verified)
    }

    // Restart after post-publish crash -> recovery adopts destination revision as verified & next run creates 0 dupes!
    do {
      let store3 = try PhotosInventoryStore(path: dbURL.path)
      let journal3 = try PublicationJournal(path: journalURL.path)
      let dest3 = AtomicFilesystemDestination(
        id: "nas", name: "NAS", rootURL: archiveRoot, faultInjector: fi)
      let pipe3 = PhotosRelayPipeline(
        library: lib, inventoryStore: store3, journal: journal3,
        stagingManager: staging, primaryDestination: dest3,
        config: PhotosPipelineConfig(enabled: true), faultInjector: fi
      )
      let recoveryRun = try await pipe3.runPilot()
      #expect(recoveryRun.revisionsCreated == 0)
      #expect(recoveryRun.skippedIdentical == 1)
      let rec3 = try #require(try store3.asset(id: a1.localIdentifier))
      #expect(rec3.status == .verified)
      #expect(rec3.currentRevisionNumber == 1)
    }
  }

  @Test("Drill 4: Staging disk full pauses cleanly, cleans up, and resumes once space returns")
  func stagingDiskFullPausesAndResumes() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let fi = FaultInjector(simulateDiskFull: true)
    let lib = MockPhotosLibraryProvider(faultInjector: fi)
    let (a1, p1) = sampleAsset()
    lib.upsertAsset(a1, componentPayloads: p1)

    let store = try PhotosInventoryStore(path: ":memory:")
    let journal = try PublicationJournal(path: ":memory:")
    let staging = StagingManager(
      rootURL: temp.appendingPathComponent("Staging"),
      minFreeBytes: 1_000_000,
      maxUsageBytes: 100_000_000,
      faultInjector: fi,
      freeBytesProvider: { _ in 50_000_000_000 }
    )
    let dest = AtomicFilesystemDestination(
      id: "nas", name: "NAS", rootURL: temp.appendingPathComponent("Archive"))

    let pipeline = PhotosRelayPipeline(
      library: lib, inventoryStore: store, journal: journal,
      stagingManager: staging, primaryDestination: dest,
      config: PhotosPipelineConfig(enabled: true), faultInjector: fi
    )

    await #expect(throws: StagingError.self) {
      _ = try await pipeline.runPilot()
    }
    let snapPaused = await pipeline.healthSnapshot()
    #expect(snapPaused.state == .pausedDiskFull)
    #expect(staging.currentStagingUsageBytes() == 0)

    // Space restored -> resumes & verifies
    await fi.setSimulateDiskFull(false)
    let resumed = try await pipeline.runPilot()
    #expect(resumed.revisionsCreated == 1)
    let snapRunning = await pipeline.healthSnapshot()
    #expect(snapRunning.state == .running)
  }
}

// MARK: - Asset availability, retention and authorization

extension Pass2FailureDrillTests {
  @Test(
    "Drill 6: Cloud-only missing originals are marked pending (never verified) with missing components list"
  )
  func cloudOnlyMissingOriginalNeverReportedBackedUp() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let lib = MockPhotosLibraryProvider()
    let (liveAsset, payloads) = sampleAsset(
      id: "CCCCCCCC-1111-2222-3333-444444444444/L0/001",
      resources: [
        PhotosResourceDescriptor(
          resourceID: "r1", kind: .originalPhoto, archivedFilename: "original.heic",
          originalFilename: "IMG_CLOUD.HEIC", uti: "public.heic", isLocallyAvailable: false),
        PhotosResourceDescriptor(
          resourceID: "r2", kind: .pairedLiveVideo, archivedFilename: "original_live.mov",
          originalFilename: "IMG_CLOUD.MOV", uti: "com.apple.quicktime-movie",
          isLocallyAvailable: false),
      ]
    )
    lib.upsertAsset(liveAsset, componentPayloads: payloads)

    let store = try PhotosInventoryStore(path: ":memory:")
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
      primaryDestination: AtomicFilesystemDestination(
        id: "nas", name: "NAS", rootURL: temp.appendingPathComponent("Archive")),
      config: PhotosPipelineConfig(enabled: true, allowNetworkDownloadForCloudOriginals: false)
    )

    let report = try await pipeline.runPilot()
    #expect(report.pendingAssets == 1)
    #expect(report.revisionsCreated == 0)

    let counts = try store.countsSummary()
    #expect(counts.verifiedCount == 0)
    #expect(counts.pendingCount == 1)

    let rec = try #require(try store.asset(id: liveAsset.localIdentifier))
    #expect(rec.status == .pending)
    #expect(rec.pendingReason == .cloudOriginalMissing)
    #expect(rec.missingComponents == ["original.heic", "original_live.mov"])
  }

  @Test("Drill 7: Conflict never overwrites and source deletion retains archived files")
  func conflictAndSourceDeletionRetention() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let archiveRoot = temp.appendingPathComponent("Archive")
    let lib = MockPhotosLibraryProvider()
    let (a1, p1) = sampleAsset(id: "DDDDDDDD-1111-2222-3333-444444444444/L0/001")
    lib.upsertAsset(a1, componentPayloads: p1)

    let (a2, p2) = sampleAsset(id: "EEEEEEEE-1111-2222-3333-444444444444/L0/001")
    lib.upsertAsset(a2, componentPayloads: p2)

    let store = try PhotosInventoryStore(path: ":memory:")
    let dest = AtomicFilesystemDestination(id: "nas", name: "NAS", rootURL: archiveRoot)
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
      primaryDestination: dest,
      config: PhotosPipelineConfig(enabled: true)
    )

    // First verify both assets
    let first = try await pipeline.runPilot()
    #expect(first.revisionsCreated == 2)

    // Pre-plant a conflicting next revision directory for a1
    let a1Rec = try #require(try store.asset(id: a1.localIdentifier))
    var a1Modified = a1
    a1Modified.caption = "Edited caption"
    let editedComp = ManifestComponent(
      role: "original_photo", filename: "original.heic",
      byteSize: Int64(p1["original.heic"]!.count),
      sha256: DigestUtils.sha256Hex(data: p1["original.heic"]!)
    )
    let expectedFP = try SidecarWriter.computeRevisionFingerprint(
      asset: a1Modified, componentDigests: [editedComp])
    let conflictRevName = SidecarWriter.revisionDirectoryName(
      revisionNumber: 2, fingerprint: expectedFP)
    let conflictDir =
      archiveRoot
      .appendingPathComponent(a1Rec.relativeAssetDir)
      .appendingPathComponent(conflictRevName)
    try FileManager.default.createDirectory(at: conflictDir, withIntermediateDirectories: true)
    let sentinelURL = conflictDir.appendingPathComponent("manifest.json")
    try Data("CORRUPT-OR-FOREIGN-CONTENT".utf8).write(to: sentinelURL)

    lib.upsertAsset(a1Modified, componentPayloads: p1)

    // Delete disposable test photo a2 at source!
    lib.removeAsset(localIdentifier: a2.localIdentifier)

    let second = try await pipeline.runPilot()
    #expect(second.conflictAssets == 1)
    #expect(second.retainedDeletedAssets == 1)

    // Conflict file was NOT overwritten!
    #expect(try String(contentsOf: sentinelURL, encoding: .utf8) == "CORRUPT-OR-FOREIGN-CONTENT")
    #expect(try store.asset(id: a1.localIdentifier)?.status == .conflict)

    // Source-deleted photo a2 retains its archive & passes SHA-256 verification!
    let a2Rec = try #require(try store.asset(id: a2.localIdentifier))
    #expect(a2Rec.status == .sourceDeletedRetained)
    let a2Ver = try await dest.verifyRevision(
      relativeAssetDir: a2Rec.relativeAssetDir,
      revisionName: try #require(a2Rec.currentRevisionName)
    )
    #expect(a2Ver.verified == true)
  }

  @Test(
    "Drill 8: .notDetermined Photos permission automatically prompts and proceeds when authorized")
  func notDeterminedAutoPromptsAndProceeds() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let lib = MockPhotosLibraryProvider(
      authState: .notDetermined,
      promptedAuthResult: .authorized
    )
    let (a1, p1) = sampleAsset(id: "BBBBBBBB-1111-2222-3333-444444444444/L0/001")
    lib.upsertAsset(a1, componentPayloads: p1)

    let archiveRoot = temp.appendingPathComponent("Archive")
    try FileManager.default.createDirectory(at: archiveRoot, withIntermediateDirectories: true)
    let dest = AtomicFilesystemDestination(
      id: "dest-prompt",
      name: "PromptTest",
      rootURL: archiveRoot,
      requireNetworkFilesystem: false
    )

    let pipeline = PhotosRelayPipeline(
      library: lib,
      inventoryStore: try PhotosInventoryStore(path: ":memory:"),
      journal: try PublicationJournal(path: ":memory:"),
      stagingManager: StagingManager(
        rootURL: temp.appendingPathComponent("Staging"),
        minFreeBytes: 1_000_000,
        maxUsageBytes: 100_000_000,
        freeBytesProvider: { _ in 50_000_000_000 }
      ),
      primaryDestination: dest,
      config: PhotosPipelineConfig(enabled: true, pilotAlbumName: "Drill")
    )

    let summary = try await pipeline.runPilot()
    #expect(summary.scannedAssets == 1)
    #expect(summary.revisionsCreated == 1)
    #expect(summary.pendingAssets == 0)
    #expect(await lib.authorizationStatus() == .authorized)
  }

  @Test("Drill 9: HTTP 401 auth failure maps to .error (never .destinationOffline) with API detail")
  func authErrorMapsToErrorNotOffline() async throws {
    actor RejectingImmichTransport: HTTPTransport {
      func send(_ request: URLRequest) async throws -> HTTPResponseData {
        if request.url?.path.hasSuffix("/api/server/ping") == true {
          return HTTPResponseData(statusCode: 200, body: Data(#"{"res":"pong"}"#.utf8))
        }
        return HTTPResponseData(
          statusCode: 401,
          body: Data(#"{"message":"Invalid API key token","error":"Unauthorized"}"#.utf8)
        )
      }
    }

    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let lib = MockPhotosLibraryProvider(authState: .authorized)
    let (a1, p1) = sampleAsset(id: "EEEEEEEE-1111-2222-3333-444444444444/L0/001")
    lib.upsertAsset(a1, componentPayloads: p1)

    let immich = ImmichDestination(
      id: "immich-401",
      name: "Immich 401",
      endpoints: [NetworkShareEndpoint(label: "LAN", shareURL: "http://192.0.2.10:2283")],
      credentialProvider: StaticImmichCredentialProvider("bad-key"),
      transport: RejectingImmichTransport(),
      indexFileURL: temp.appendingPathComponent("idx.json")
    )

    let pipeline = PhotosRelayPipeline(
      library: lib,
      inventoryStore: try PhotosInventoryStore(path: ":memory:"),
      journal: try PublicationJournal(path: ":memory:"),
      stagingManager: StagingManager(
        rootURL: temp.appendingPathComponent("Staging"),
        minFreeBytes: 1_000_000,
        maxUsageBytes: 100_000_000,
        freeBytesProvider: { _ in 50_000_000_000 }
      ),
      primaryDestination: immich,
      config: PhotosPipelineConfig(enabled: true)
    )

    do {
      _ = try await pipeline.runBoundedBackfill(batchSize: 5)
      Issue.record("Expected HTTP 401 error to be thrown")
    } catch let err as DestinationError {
      if case .httpError(let code, let detail) = err {
        #expect(code == 401)
        #expect(detail.contains("Invalid API key token"))
      } else {
        Issue.record("Expected DestinationError.httpError, got \(err)")
      }
    }

    let snap = await pipeline.healthSnapshot()
    #expect(snap.state == .error)
    #expect(snap.state != .destinationOffline)
    #expect(snap.activeOperation == "Authentication failed (HTTP 401)")
  }
}
