import Foundation
import Testing

@testable import RelayCore

private actor FailingTestPipeline: ManagedPipeline {
  let id: String
  let kind: PipelineKind = .photosArchive
  let displayName: String
  private var state: PipelineState = .idle
  private var errMsg: String?

  init(id: String, displayName: String) {
    self.id = id
    self.displayName = displayName
  }

  func start() async {
    state = .permissionDenied
    errMsg = "Photos permission denied"
  }

  func stop() async {
    state = .idle
  }

  func handleSystemSleep() async {}
  func handleSystemWake() async {}

  func healthSnapshot() async -> PipelineHealthSnapshot {
    PipelineHealthSnapshot(
      id: id, kind: kind, displayName: displayName, state: state, errorMessage: errMsg)
  }
}

private actor HealthyTestPipeline: ManagedPipeline {
  let id: String
  let kind: PipelineKind = .messagesGmail
  let displayName: String
  private var state: PipelineState = .idle
  private(set) var wakeCount = 0

  init(id: String, displayName: String) {
    self.id = id
    self.displayName = displayName
  }

  func start() async {
    state = .running
  }

  func stop() async {
    state = .idle
  }

  func handleSystemSleep() async {}
  func handleSystemWake() async {
    wakeCount += 1
  }

  func healthSnapshot() async -> PipelineHealthSnapshot {
    PipelineHealthSnapshot(id: id, kind: kind, displayName: displayName, state: state)
  }
}

@Suite("RelayCore Tests")
struct RelayCoreTests {
  private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("mac-relay-core-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  @Test("PipelineSupervisor isolates permission-denied pipeline from healthy sibling pipeline")
  func supervisorIsolatesPipelines() async {
    let supervisor = PipelineSupervisor()
    let photos = FailingTestPipeline(id: "photos", displayName: "Photos")
    let messages = HealthyTestPipeline(id: "messages", displayName: "Messages")

    await supervisor.register(photos)
    await supervisor.register(messages)
    await supervisor.startAll()
    try? await Task.sleep(nanoseconds: 50_000_000)

    let snapshots = await supervisor.healthSnapshots()
    #expect(snapshots.count == 2)
    let photosSnap = snapshots.first { $0.id == "photos" }
    let msgSnap = snapshots.first { $0.id == "messages" }
    #expect(photosSnap?.state == .permissionDenied)
    #expect(msgSnap?.state == .running)

    await supervisor.handleSystemWake()
    let wakes = await messages.wakeCount
    #expect(wakes == 1)
    await supervisor.stopAll()
  }

  @Test("MultiRelayConfigStore migrates legacy imsg-relay state non-destructively")
  func legacyMigrationPreservesOriginals() throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let newConfigURL = temp.appendingPathComponent("mac-relay/config.json")
    let legacyConfigURL = temp.appendingPathComponent("imsg-relay/config.json")
    let legacyDBURL = temp.appendingPathComponent("imsg-relay/state.sqlite")
    try FileManager.default.createDirectory(
      at: legacyConfigURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("{\"userEmail\":\"user@example.com\"}".utf8).write(to: legacyConfigURL)
    try Data("sqlite-stub".utf8).write(to: legacyDBURL)

    let store = MultiRelayConfigStore(
      fileURL: newConfigURL,
      legacyConfigURL: legacyConfigURL,
      legacyStateDBURL: legacyDBURL
    )
    let report = try store.migrateFromLegacyIfNeeded()
    #expect(report.configMigrated == true)
    #expect(report.legacyConfigDetected == true)
    #expect(report.legacyStateDBDetected == true)

    let loaded = try store.load()
    #expect(loaded.messagesGmailEnabled == true)
    #expect(loaded.legacyStateDatabasePath == legacyDBURL.path)
    #expect(loaded.legacyMigratedAt != nil)
    // Legacy files untouched
    #expect(FileManager.default.fileExists(atPath: legacyConfigURL.path))
    #expect(FileManager.default.fileExists(atPath: legacyDBURL.path))
  }

  @Test("StagingManager enforces disk free floor and cleans orphans")
  func stagingDiskFloorAndCleanup() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let lowSpaceMgr = StagingManager(
      rootURL: temp.appendingPathComponent("staging"),
      minFreeBytes: 5_000_000_000,
      maxUsageBytes: 10_000_000_000,
      freeBytesProvider: { _ in 1_000_000 }
    )

    var threwDiskFull = false
    do {
      _ = try await lowSpaceMgr.prepareDirectory(intentID: "intent-low")
    } catch let err as StagingError {
      if case .diskFull = err {
        threwDiskFull = true
      }
    }
    #expect(threwDiskFull)

    let okMgr = StagingManager(
      rootURL: temp.appendingPathComponent("staging"),
      minFreeBytes: 1_000_000,
      maxUsageBytes: 100_000_000,
      freeBytesProvider: { _ in 50_000_000_000 }
    )
    let dir1 = try await okMgr.prepareDirectory(intentID: "keep-me")
    let dir2 = try await okMgr.prepareDirectory(intentID: "orphan-1")
    try Data("a".utf8).write(to: dir1.appendingPathComponent("file.txt"))
    try Data("b".utf8).write(to: dir2.appendingPathComponent("file.txt"))

    let removed = okMgr.cleanupOrphans(keeping: ["keep-me"])
    #expect(removed == 1)
    #expect(FileManager.default.fileExists(atPath: dir1.path))
    #expect(!FileManager.default.fileExists(atPath: dir2.path))
  }

  @Test(
    "AtomicFilesystemDestination blocks unmounted stub, publishes atomically, and rejects conflicts"
  )
  func atomicDestinationSafety() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let archiveRoot = temp.appendingPathComponent("archive")
    let stageDir = temp.appendingPathComponent("stage/rev-0001")
    try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)

    let payload = Data("hello-image-bytes".utf8)
    try payload.write(to: stageDir.appendingPathComponent("original.heic"))
    let sha = DigestUtils.sha256Hex(data: payload)

    let stubManifest = ArchiveManifest(
      assetID: "asset-1",
      revisionName: "rev-0001_aaaaaaaa",
      revisionNumber: 1,
      revisionFingerprint: "fp-1",
      effectiveCreationDate: Date(timeIntervalSince1970: 1_700_000_000),
      mediaType: "image",
      components: [
        ManifestComponent(
          role: "original_photo", filename: "original.heic", byteSize: Int64(payload.count),
          sha256: sha)
      ]
    )
    let enc = JSONEncoder()
    enc.dateEncodingStrategy = .iso8601
    let manifestData = try enc.encode(stubManifest)
    try manifestData.write(to: stageDir.appendingPathComponent("manifest.json"))
    let manifestSha = DigestUtils.sha256Hex(data: manifestData)
    let staged = StagedRevision(
      assetID: "asset-1",
      revisionName: "rev-0001_aaaaaaaa",
      revisionNumber: 1,
      fingerprint: "fp-1",
      directoryURL: stageDir,
      filenames: ["original.heic", "manifest.json"],
      manifest: ArchiveManifest(
        assetID: "asset-1",
        revisionName: "rev-0001_aaaaaaaa",
        revisionNumber: 1,
        revisionFingerprint: "fp-1",
        effectiveCreationDate: Date(timeIntervalSince1970: 1_700_000_000),
        mediaType: "image",
        components: [
          ManifestComponent(
            role: "original_photo", filename: "original.heic", byteSize: Int64(payload.count),
            sha256: sha),
          ManifestComponent(
            role: "manifest", filename: "manifest.json", byteSize: Int64(manifestData.count),
            sha256: manifestSha),
        ]
      )
    )

    // 1. Mount-stub guard blocks APFS path when requireNetworkFilesystem = true
    let strictSMB = AtomicFilesystemDestination(
      id: "smb-strict",
      name: "Strict SMB",
      rootURL: archiveRoot,
      requireNetworkFilesystem: true,
      filesystemTypeProvider: { _ in "apfs" }
    )
    var blockedUnmounted = false
    do {
      _ = try await strictSMB.checkHealth()
    } catch let err as DestinationError {
      if case .unmountedStub = err {
        blockedUnmounted = true
      }
    }
    #expect(blockedUnmounted)

    // 2. Normal local publish succeeds and verifies
    let dest = AtomicFilesystemDestination(
      id: "smb-test",
      name: "Test Archive",
      rootURL: archiveRoot,
      requireNetworkFilesystem: false
    )
    let journal = try PublicationJournal(path: ":memory:")
    let outcome1 = try await dest.publishRevision(
      staged,
      relativeAssetDir: "2023/11/2023-11-14_asset1",
      intentID: "intent-1",
      journal: journal,
      faultInjector: nil
    )
    guard case .published(let revName, _) = outcome1 else {
      Issue.record("Expected published outcome, got \(outcome1)")
      return
    }
    #expect(revName == "rev-0001_aaaaaaaa")

    // 3. Re-publishing identical staged revision adopts cleanly without overwriting
    let outcome2 = try await dest.publishRevision(
      staged,
      relativeAssetDir: "2023/11/2023-11-14_asset1",
      intentID: "intent-2",
      journal: journal,
      faultInjector: nil
    )
    #expect(outcome2 == .alreadyPresentIdentical(revisionName: "rev-0001_aaaaaaaa"))

    // 4. Different fingerprint at same revision name -> conflict, never overwrites
    let conflictStaged = StagedRevision(
      assetID: "asset-1",
      revisionName: "rev-0001_aaaaaaaa",
      revisionNumber: 1,
      fingerprint: "fp-DIFFERENT",
      directoryURL: stageDir,
      filenames: ["original.heic", "manifest.json"],
      manifest: staged.manifest
    )
    let outcome3 = try await dest.publishRevision(
      conflictStaged,
      relativeAssetDir: "2023/11/2023-11-14_asset1",
      intentID: "intent-3",
      journal: journal,
      faultInjector: nil
    )
    guard case .conflict = outcome3 else {
      Issue.record("Expected conflict outcome, got \(outcome3)")
      return
    }
  }

  @Test("OffNASBackupMonitor detects ok, stale, unverified, and missing markers")
  func offNASMonitorStates() throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let monitor = OffNASBackupMonitor()
    #expect(monitor.evaluate(archiveRootURL: temp).state == .missing)

    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let now = Date()

    let okMarker = OffNASBackupMarker(
      completedAt: now.addingTimeInterval(-3600),
      tool: "restic",
      snapshotID: "snap123",
      target: "b2:bucket",
      verified: true
    )
    try encoder.encode(okMarker).write(
      to: temp.appendingPathComponent(".mac-relay-backup-status.json"))
    #expect(monitor.evaluate(archiveRootURL: temp, maxStaleHours: 24, now: now).state == .ok)

    let staleMarker = OffNASBackupMarker(
      completedAt: now.addingTimeInterval(-72 * 3600),
      tool: "restic",
      snapshotID: "snap122",
      target: "b2:bucket",
      verified: true
    )
    try encoder.encode(staleMarker).write(
      to: temp.appendingPathComponent(".mac-relay-backup-status.json"))
    #expect(monitor.evaluate(archiveRootURL: temp, maxStaleHours: 48, now: now).state == .stale)

    let unverifiedMarker = OffNASBackupMarker(
      completedAt: now.addingTimeInterval(-600),
      tool: "pbs",
      snapshotID: "snap124",
      target: "pbs:offsite",
      verified: false
    )
    try encoder.encode(unverifiedMarker).write(
      to: temp.appendingPathComponent(".mac-relay-backup-status.json"))
    #expect(
      monitor.evaluate(archiveRootURL: temp, maxStaleHours: 48, now: now).state == .unverified)
  }
}
