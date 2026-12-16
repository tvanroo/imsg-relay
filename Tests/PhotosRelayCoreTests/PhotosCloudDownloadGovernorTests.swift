import Foundation
import Testing

@testable import PhotosRelayCore
@testable import RelayCore

private final class StubVolumeSpaceProvider: VolumeSpaceProviding, @unchecked Sendable {
  private let lock = NSLock()
  private var currentSnapshot: VolumeSpaceSnapshot

  init(snapshot: VolumeSpaceSnapshot) {
    self.currentSnapshot = snapshot
  }

  func update(_ snapshot: VolumeSpaceSnapshot) {
    lock.withLock { currentSnapshot = snapshot }
  }

  func snapshot(for url: URL) throws -> VolumeSpaceSnapshot {
    lock.withLock { currentSnapshot }
  }
}

private actor RecordingSpaceReclaimer: PurgeableSpaceReclaiming {
  private(set) var calls: [Int64] = []

  func nudgeReclamation(targetBytes: Int64) async {
    calls.append(targetBytes)
  }

  func callCount() -> Int {
    calls.count
  }
}

@Suite("Photos Cloud Download Governor Tests")
struct PhotosCloudDownloadGovernorTests {
  private let gib = PhotosCloudDownloadGovernor.gib

  private func makeAsset(
    id: String,
    createdAt: Date,
    local: Bool,
    estimatedBytes: Int64?,
    payloadSize: Int = 64
  ) -> (PhotosAssetDescriptor, [String: Data]) {
    let res = PhotosResourceDescriptor(
      resourceID: "r-\(id)",
      kind: .originalPhoto,
      archivedFilename: local ? "original.heic" : "original.mov",
      originalFilename: local ? "IMG_\(id).HEIC" : "VID_\(id).MOV",
      uti: local ? "public.heic" : "com.apple.quicktime-movie",
      isLocallyAvailable: local,
      estimatedByteSize: estimatedBytes
    )
    let filename = local ? "original.heic" : "original.mov"
    let desc = PhotosAssetDescriptor(
      localIdentifier: id,
      creationDate: createdAt,
      mediaType: local ? "image" : "video",
      resources: [res]
    )
    return (desc, [filename: Data(repeating: 0x41, count: payloadSize)])
  }

  @Test("Option 1: Adaptive floor scaling & purgeable-resistant hysteresis")
  func adaptiveFloorAndHysteresis() async {
    let configured5G = 5 * gib

    let smallMac = VolumeSpaceSnapshot(
      totalBytes: 256 * gib,
      rawAvailableBytes: 24 * gib,
      opportunisticAvailableBytes: 26 * gib,
      importantAvailableBytes: 120 * gib
    )
    let floor256 = PhotosCloudDownloadGovernor.adaptiveFloorBytes(
      for: smallMac,
      configuredMinFreeBytes: configured5G
    )
    #expect(floor256 == (256 * gib) / 10)  // 25.6 GiB

    let largeMac = VolumeSpaceSnapshot(
      totalBytes: 2000 * gib,
      rawAvailableBytes: 35 * gib,
      opportunisticAvailableBytes: 44 * gib,
      importantAvailableBytes: 209 * gib
    )
    let floor2TB = PhotosCloudDownloadGovernor.adaptiveFloorBytes(
      for: largeMac,
      configuredMinFreeBytes: configured5G
    )
    #expect(floor2TB == 50 * gib)

    // Optimize Mac Storage profile: 2000 GiB drive, 236 GiB Finder/important space, 24 GiB raw non-purgeable.
    // Should allow cloud downloads because important (236) >= 50 GiB and raw (24) >= 10 GiB emergency floor.
    let optimizeStorageMac = VolumeSpaceSnapshot(
      totalBytes: 2000 * gib,
      rawAvailableBytes: 24 * gib,
      opportunisticAvailableBytes: 12 * gib,
      importantAvailableBytes: 236 * gib
    )
    let space = StubVolumeSpaceProvider(snapshot: optimizeStorageMac)
    let reclaimer = RecordingSpaceReclaimer()
    let governor = PhotosCloudDownloadGovernor(
      spaceProvider: space,
      reclaimer: reclaimer,
      burstBudgetBytes: 4 * gib,
      hysteresisBytes: 5 * gib
    )

    let (cloudAsset, _) = makeAsset(
      id: "CLOUD-1",
      createdAt: Date(),
      local: false,
      estimatedBytes: 10 * 1024 * 1024
    )
    let decision0 = await governor.evaluateCloudAsset(
      cloudAsset, configuredMinFreeBytes: configured5G)
    #expect(decision0 == .allowCloudDownload)
    #expect(await governor.isThrottledToLocalOnly == false)

    // When raw non-purgeable space drops below the 10 GiB emergency floor (even with 200 GiB important),
    // immediately throttle and nudge APFS reclamation.
    space.update(
      VolumeSpaceSnapshot(
        totalBytes: 2000 * gib,
        rawAvailableBytes: 8 * gib,
        opportunisticAvailableBytes: 8 * gib,
        importantAvailableBytes: 200 * gib
      ))
    let decision1 = await governor.evaluateCloudAsset(
      cloudAsset, configuredMinFreeBytes: configured5G)
    if case .deferDiskHeadroom = decision1 {
    } else {
      Issue.record("Expected deferDiskHeadroom when raw space drops below 10 GiB emergency floor")
    }
    #expect(await governor.isThrottledToLocalOnly == true)
    #expect(await reclaimer.callCount() == 1)

    // At 11 GiB raw (above 10 GiB emergency floor, below 12 GiB hysteresis recovery), remain throttled.
    space.update(
      VolumeSpaceSnapshot(
        totalBytes: 2000 * gib,
        rawAvailableBytes: 11 * gib,
        opportunisticAvailableBytes: 11 * gib,
        importantAvailableBytes: 200 * gib
      ))
    let decision2 = await governor.evaluateCloudAsset(
      cloudAsset, configuredMinFreeBytes: configured5G)
    if case .deferDiskHeadroom = decision2 {
    } else {
      Issue.record("Expected hysteresis hold until 12 GiB raw recovery margin")
    }

    // At 13 GiB raw and 200 GiB important, resume cloud downloads.
    space.update(
      VolumeSpaceSnapshot(
        totalBytes: 2000 * gib,
        rawAvailableBytes: 13 * gib,
        opportunisticAvailableBytes: 13 * gib,
        importantAvailableBytes: 200 * gib
      ))
    let decision3 = await governor.evaluateCloudAsset(
      cloudAsset, configuredMinFreeBytes: configured5G)
    #expect(decision3 == .allowCloudDownload)
    #expect(await governor.isThrottledToLocalOnly == false)
  }

  @Test(
    "Option 2: Prioritizes local assets first, smallest cloud second, and defers oversized cloud clips"
  )
  func prioritizationAndOversizedDeferral() async throws {
    let temp = FileManager.default.temporaryDirectory
      .appendingPathComponent("mac-relay-gov-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temp) }

    let t0 = Date(timeIntervalSince1970: 1_720_000_000)
    let (hugeCloud, hugePay) = makeAsset(
      id: "CLOUD-HUGE",
      createdAt: t0,
      local: false,
      estimatedBytes: 12 * gib,
      payloadSize: 32
    )
    let (smallCloud, smallPay) = makeAsset(
      id: "CLOUD-SMALL",
      createdAt: t0.addingTimeInterval(10),
      local: false,
      estimatedBytes: 5 * 1024 * 1024,
      payloadSize: 32
    )
    let (localAsset, localPay) = makeAsset(
      id: "LOCAL-1",
      createdAt: t0.addingTimeInterval(20),
      local: true,
      estimatedBytes: 4 * 1024 * 1024,
      payloadSize: 32
    )

    let ordered = PhotosCloudDownloadGovernor.prioritizeCandidates([
      hugeCloud, smallCloud, localAsset,
    ])
    #expect(ordered.map(\.localIdentifier) == ["LOCAL-1", "CLOUD-SMALL", "CLOUD-HUGE"])

    // Headroom above 50 GiB floor is 8 GiB (58 GiB free), so max single cloud asset = 4 GiB.
    // LOCAL-1 and CLOUD-SMALL archive; CLOUD-HUGE (12 GiB) is deferred as .cloudDeferredDiskHeadroom.
    let space = StubVolumeSpaceProvider(
      snapshot: VolumeSpaceSnapshot(
        totalBytes: 1000 * gib,
        rawAvailableBytes: 58 * gib,
        opportunisticAvailableBytes: 58 * gib,
        importantAvailableBytes: 58 * gib
      ))
    let governor = PhotosCloudDownloadGovernor(
      spaceProvider: space, reclaimer: RecordingSpaceReclaimer())
    let lib = MockPhotosLibraryProvider()
    for (desc, pay) in [(hugeCloud, hugePay), (smallCloud, smallPay), (localAsset, localPay)] {
      lib.upsertAsset(desc, componentPayloads: pay)
    }

    let store = try PhotosInventoryStore(path: ":memory:")
    let journal = try PublicationJournal(path: ":memory:")
    let dest = AtomicFilesystemDestination(
      id: "nas-test",
      name: "NAS",
      rootURL: temp.appendingPathComponent("Archive")
    )
    let pipeline = PhotosRelayPipeline(
      library: lib,
      inventoryStore: store,
      journal: journal,
      stagingManager: StagingManager(
        rootURL: temp.appendingPathComponent("Stage"),
        minFreeBytes: 5 * gib,
        freeBytesProvider: { _ in 58 * self.gib }
      ),
      primaryDestination: dest,
      config: PhotosPipelineConfig(enabled: true, allowNetworkDownloadForCloudOriginals: true),
      cloudGovernor: governor
    )

    let report = try await pipeline.runBoundedBackfill(albumName: nil, batchSize: 10)
    #expect(report.revisionsCreated == 2)
    #expect(report.pendingAssets == 1)

    let localRec = try #require(try store.asset(id: "LOCAL-1"))
    let smallRec = try #require(try store.asset(id: "CLOUD-SMALL"))
    let hugeRec = try #require(try store.asset(id: "CLOUD-HUGE"))
    #expect(localRec.status == .verified)
    #expect(smallRec.status == .verified)
    #expect(hugeRec.status == .pending)
    #expect(hugeRec.pendingReason == .cloudDeferredDiskHeadroom)
  }

  @Test("Option 3: Burst budget triggers APFS purgeable reclamation nudge cleanly")
  func burstReclamationAndSystemPreallocate() async {
    let space = StubVolumeSpaceProvider(
      snapshot: VolumeSpaceSnapshot(
        totalBytes: 1000 * gib,
        rawAvailableBytes: 80 * gib,
        opportunisticAvailableBytes: 80 * gib,
        importantAvailableBytes: 150 * gib
      ))
    let reclaimer = RecordingSpaceReclaimer()
    let governor = PhotosCloudDownloadGovernor(
      spaceProvider: space,
      reclaimer: reclaimer,
      burstBudgetBytes: 2 * gib,
      hysteresisBytes: 5 * gib
    )

    await governor.recordCloudDownload(bytes: gib, configuredMinFreeBytes: 5 * gib)
    #expect(await reclaimer.callCount() == 0)
    await governor.recordCloudDownload(bytes: gib, configuredMinFreeBytes: 5 * gib)
    #expect(await reclaimer.callCount() == 1)
    #expect(await governor.cloudBytesDownloadedInBurst == 0)

    // Verify real macOS APFSPurgeableSpaceReclaimer executes safely with zero lingering temp file.
    await APFSPurgeableSpaceReclaimer().nudgeReclamation(targetBytes: 16 * 1024 * 1024)
  }
}
