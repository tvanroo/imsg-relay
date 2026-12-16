import Foundation
import Testing

@testable import PhotosRelayCore
@testable import RelayCore

@Suite("Pass 3 Backfill, Reconciliation, and Restore Tests")
struct Pass3BackfillAndRestoreTests {
  private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("mac-relay-pass3-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func makeAsset(
    id: String,
    createdAt: Date,
    isHidden: Bool = false,
    albums: [String] = [],
    caption: String? = nil,
    local: Bool = true
  ) -> (PhotosAssetDescriptor, [String: Data]) {
    let res = PhotosResourceDescriptor(
      resourceID: "r-\(id)",
      kind: .originalPhoto,
      archivedFilename: "original.heic",
      originalFilename: "IMG_\(id.prefix(4)).HEIC",
      uti: "public.heic",
      isLocallyAvailable: local
    )
    let desc = PhotosAssetDescriptor(
      localIdentifier: id,
      creationDate: createdAt,
      mediaType: "image",
      isHidden: isHidden,
      albumNames: albums,
      caption: caption,
      resources: [res]
    )
    return (desc, ["original.heic": Data("PAYLOAD-\(id)".utf8)])
  }

  @Test(
    "Baseline inventory, bounded backfill, exhaustive reconciliation, off-NAS marker, and dual restore verification"
  )
  func pass3BackfillReconcileAndRestore() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let archiveRoot = temp.appendingPathComponent("NASArchive")
    let stagingRoot = temp.appendingPathComponent("Staging")
    let independentRoot = temp.appendingPathComponent("IndependentCopy")
    let snapshotRoot = temp.appendingPathComponent("ZFS_Snapshot_RO")

    let lib = MockPhotosLibraryProvider()
    let baseTime = Date(timeIntervalSince1970: 1_720_000_000)

    // 5 exportable assets
    for idx in 1...5 {
      let (a, p) = makeAsset(
        id: "EXPORT-000\(idx)-AAAA/L0/001",
        createdAt: baseTime.addingTimeInterval(TimeInterval(idx * 600)),
        caption: "Exported Asset \(idx)"
      )
      lib.upsertAsset(a, componentPayloads: p)
    }

    // 2 cloud-only pending assets (P1 is older than P2)
    let (p1, pp1) = makeAsset(
      id: "PENDING-OLDEST-0001/L0/001",
      createdAt: baseTime.addingTimeInterval(60),
      local: false
    )
    let (p2, pp2) = makeAsset(
      id: "PENDING-NEWER-0002/L0/001",
      createdAt: baseTime.addingTimeInterval(1800),
      local: false
    )
    lib.upsertAsset(p1, componentPayloads: pp1)
    lib.upsertAsset(p2, componentPayloads: pp2)

    // 2 excluded assets (1 hidden, 1 excluded album)
    let (ex1, exp1) = makeAsset(
      id: "EXCLUDED-HIDDEN-0001/L0/001",
      createdAt: baseTime.addingTimeInterval(120),
      isHidden: true
    )
    let (ex2, exp2) = makeAsset(
      id: "EXCLUDED-ALBUM-0002/L0/001",
      createdAt: baseTime.addingTimeInterval(240),
      albums: ["Private-Skip"]
    )
    lib.upsertAsset(ex1, componentPayloads: exp1)
    lib.upsertAsset(ex2, componentPayloads: exp2)

    let store = try PhotosInventoryStore(path: ":memory:")
    let journal = try PublicationJournal(path: ":memory:")
    let staging = StagingManager(
      rootURL: stagingRoot,
      minFreeBytes: 1_000_000,
      maxUsageBytes: 100_000_000,
      freeBytesProvider: { _ in 50_000_000_000 }
    )
    let primaryDest = AtomicFilesystemDestination(
      id: "nas-smb", name: "NAS Archive", rootURL: archiveRoot)
    let independentDest = AtomicFilesystemDestination(
      id: "indep-vol", name: "Independent Copy", kind: .localVolume, rootURL: independentRoot)

    let cfg = PhotosPipelineConfig(
      enabled: true,
      excludedAlbumNames: ["Private-Skip"],
      excludeHidden: true,
      excludeTrashed: true,
      allowNetworkDownloadForCloudOriginals: false,
      batchSize: 2,
      offNASMaxStaleHours: 48
    )

    let pipeline = PhotosRelayPipeline(
      library: lib,
      inventoryStore: store,
      journal: journal,
      stagingManager: staging,
      primaryDestination: primaryDest,
      secondaryDestinations: [independentDest],
      config: cfg
    )

    // 1. Capture Baseline Inventory (9 total)
    let baselineCount = try await pipeline.captureBaselineInventory()
    #expect(baselineCount == 9)

    // 2. Bounded-batch Backfill (batchSize=2 across 5 exportable -> multiple batches)
    let backfill = try await pipeline.runBoundedBackfill(batchSize: 2)
    #expect(backfill.revisionsCreated == 5)
    #expect(backfill.secondaryDeliveriesSucceeded == 5)
    #expect(backfill.secondaryDeliveriesFailed == 0)

    // 3. Execute scripts/write-offnas-status.sh to write .mac-relay-backup-status.json
    let repoRoot = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
    let helperScript = repoRoot.appendingPathComponent("scripts/write-offnas-status.sh")
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/bin/bash")
    proc.arguments = [
      helperScript.path,
      "--archive-root", archiveRoot.path,
      "--tool", "restic",
      "--snapshot-id", "abc12345",
      "--target", "b2:offsite-photos",
      "--verified", "true",
      "--bytes", "4096",
    ]
    try proc.run()
    proc.waitUntilExit()
    #expect(proc.terminationStatus == 0)

    // 4. Exhaustive Reconciliation Report
    let report = try await pipeline.generateReconciliationReport(writeReportFile: true)
    #expect(report.counts.totalBaseline == 9)
    #expect(report.counts.verifiedCount == 5)
    #expect(report.counts.pendingCount == 2)
    #expect(report.counts.excludedCount == 2)
    #expect(report.counts.accountedTotal == report.counts.totalBaseline)

    #expect(report.oldestPendingItem?.assetID == p1.localIdentifier)
    #expect(report.oldestPendingItem?.reason == .cloudOriginalMissing)
    #expect(report.missingComponents.count == 2)
    #expect(report.lastVerifiedDeliveryAt != nil)
    #expect(report.lastOffNASBackup.state == .ok)
    #expect(report.lastOffNASBackup.snapshotID == "abc12345")
    #expect(report.reportFilePath != nil)
    if let rp = report.reportFilePath {
      #expect(FileManager.default.fileExists(atPath: rp))
    }

    // 5. Restore sample from simulated NAS Snapshot AND Independent Copy
    try FileManager.default.copyItem(at: archiveRoot, to: snapshotRoot)
    let verifier = RestoreVerifier()
    let snapReport = try await verifier.verifyFilesystemSample(
      from: snapshotRoot, label: "NAS-Snapshot", sampleCount: 5)
    let copyReport = try await verifier.verifyFilesystemSample(
      from: independentRoot, label: "Independent-Copy", sampleCount: 5)
    let dual = DualRestoreVerificationReport(
      snapshotReport: snapReport, independentCopyReport: copyReport)

    #expect(snapReport.sampledAssetCount == 5)
    #expect(copyReport.sampledAssetCount == 5)
    #expect(dual.allPassed == true)
    #expect(snapReport.assets.allSatisfy { $0.xmpCaption?.hasPrefix("Exported Asset") == true })

    // 6. Prove tamper/corruption detection catches bad bytes on restore
    let sampleAssetDir = try #require(try await primaryDest.listAssetDirectories().first)
    let latest = try #require(
      try await primaryDest.readLatestPointer(relativeAssetDir: sampleAssetDir))
    let corruptedFile =
      snapshotRoot
      .appendingPathComponent(sampleAssetDir)
      .appendingPathComponent(latest.currentRevision)
      .appendingPathComponent("original.heic")
    try Data("CORRUPTED".utf8).write(to: corruptedFile)

    let corruptedRestore = try await verifier.verifyFilesystemSample(
      from: snapshotRoot, label: "Corrupted-Snapshot", sampleCount: 5)
    #expect(corruptedRestore.allPassed == false)
    #expect(corruptedRestore.failedCount >= 1)
  }
}

// MARK: - Backfill recovery and progress

extension Pass3BackfillAndRestoreTests {
  @Test("Backfill checkpoint auto-resumes clean interruption and halts after repeated crashes")
  func backfillCrashLoopProtection() throws {
    let store = try PhotosInventoryStore(path: ":memory:")
    let clean = PhotosBackfillCheckpoint(
      cursorOffset: 50,
      startedAt: Date(),
      updatedAt: Date(),
      cleanlyInterrupted: true,
      consecutiveUncleanStarts: 2,
      processedCount: 50
    )
    try store.saveBackfillCheckpoint(clean)
    #expect(try store.loadBackfillCheckpoint()?.shouldAutoResume == true)

    let crashLoop = PhotosBackfillCheckpoint(
      cursorOffset: 50,
      startedAt: Date(),
      updatedAt: Date(),
      cleanlyInterrupted: false,
      consecutiveUncleanStarts: 3,
      processedCount: 50
    )
    try store.saveBackfillCheckpoint(crashLoop)
    #expect(try store.loadBackfillCheckpoint()?.shouldAutoResume == false)
  }

  @Test(
    "Bounded backfill runs O(N), emits live syncing progress, and skips unchanged verified assets")
  func linearBackfillProgressAndVerifiedSkip() async throws {
    final class CountingPhotosLibraryProvider: PhotosLibraryProviding, @unchecked Sendable {
      private let inner: MockPhotosLibraryProvider
      private let lock = NSLock()
      private(set) var fetchCount = 0
      private(set) var exportCount = 0

      init(_ inner: MockPhotosLibraryProvider) {
        self.inner = inner
      }

      func authorizationStatus() async -> PhotosAuthorizationState {
        await inner.authorizationStatus()
      }

      func requestAuthorizationIfNeeded() async -> PhotosAuthorizationState {
        await inner.requestAuthorizationIfNeeded()
      }

      func fetchAssets(albumName: String?) async throws -> [PhotosAssetDescriptor] {
        lock.withLock { fetchCount += 1 }
        return try await inner.fetchAssets(albumName: albumName)
      }

      func exportResource(
        _ resource: PhotosResourceDescriptor,
        forAssetID assetID: String,
        to destinationURL: URL,
        allowNetworkAccess: Bool
      ) async throws {
        lock.withLock { exportCount += 1 }
        try await inner.exportResource(
          resource,
          forAssetID: assetID,
          to: destinationURL,
          allowNetworkAccess: allowNetworkAccess
        )
      }
    }

    final class ProgressBox: @unchecked Sendable {
      private let lock = NSLock()
      var updates: [PhotosProgressUpdate] = []

      func append(_ u: PhotosProgressUpdate) {
        lock.withLock { updates.append(u) }
      }
    }

    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let archiveRoot = temp.appendingPathComponent("Archive", isDirectory: true)
    let stageRoot = temp.appendingPathComponent("Stage", isDirectory: true)
    try FileManager.default.createDirectory(at: archiveRoot, withIntermediateDirectories: true)

    let mockLib = MockPhotosLibraryProvider(authState: .authorized)
    let baseDate = Date(timeIntervalSince1970: 1_710_000_000)
    for i in 1...5 {
      let (desc, payload) = makeAsset(id: "LIN-000\(i)/L0/001", createdAt: baseDate)
      mockLib.upsertAsset(desc, componentPayloads: payload)
    }

    let countingLib = CountingPhotosLibraryProvider(mockLib)
    let store = try PhotosInventoryStore(path: temp.appendingPathComponent("inv.sqlite").path)
    let journal = try PublicationJournal(path: temp.appendingPathComponent("journal.sqlite").path)
    let staging = StagingManager(
      rootURL: stageRoot, minFreeBytes: 1_000_000, maxUsageBytes: 100_000_000)
    let dest = AtomicFilesystemDestination(id: "nas-test", name: "TestNAS", rootURL: archiveRoot)
    let box = ProgressBox()

    let pipeline = PhotosRelayPipeline(
      library: countingLib,
      inventoryStore: store,
      journal: journal,
      stagingManager: staging,
      primaryDestination: dest,
      config: PhotosPipelineConfig(enabled: true, batchSize: 2),
      onProgress: { update in
        box.append(update)
      }
    )

    // Pass 1 of backfill across batchSize=2 for 5 assets: must fetch ONCE (O(N)), export 5 times
    let firstRun = try await pipeline.runBoundedBackfill(batchSize: 2)
    #expect(firstRun.revisionsCreated == 5)
    #expect(countingLib.fetchCount == 1)
    #expect(countingLib.exportCount == 5)
    #expect(box.updates.contains { $0.state == .syncing })
    #expect(box.updates.last?.verifiedCount == 5)

    let checkpoint = PhotosBackfillCheckpoint(
      cursorOffset: 4, startedAt: baseDate, updatedAt: baseDate, cleanlyInterrupted: false,
      consecutiveUncleanStarts: 3, processedCount: 4)
    try store.saveBackfillCheckpoint(checkpoint)
    await #expect(throws: PhotosBackfillError.recoveryRequired) {
      try await pipeline.runBoundedBackfill(batchSize: 2)
    }
    #expect(box.updates.last?.state == .paused)
    await pipeline.handleSystemSleep()
    await pipeline.stop()
    #expect(try store.loadBackfillCheckpoint() == checkpoint)
    #expect(countingLib.fetchCount == 1)

    // An explicit retry revalidates access. A handled denial must not count as a crash.
    mockLib.setAuthorizationState(.denied)
    await #expect(throws: PhotosExtractionError.self) {
      try await pipeline.runBoundedBackfill(batchSize: 2, start: .userInitiated)
    }
    let saved = try #require(try store.loadBackfillCheckpoint())
    #expect(saved.cleanlyInterrupted)
    #expect(saved.consecutiveUncleanStarts == 0)
    #expect(saved.processedCount == 4)
    #expect(saved.cursorOffset == 4)

    mockLib.setAuthorizationState(.authorized)
    try store.saveBackfillCheckpoint(checkpoint)
    let secondRun = try await pipeline.runBoundedBackfill(batchSize: 2, start: .userInitiated)
    #expect(try store.loadBackfillCheckpoint() == nil)
    #expect(secondRun.revisionsCreated == 0)
    #expect(secondRun.skippedIdentical == 5)
    #expect(countingLib.fetchCount == 2)
    #expect(countingLib.exportCount == 5)
  }
}
