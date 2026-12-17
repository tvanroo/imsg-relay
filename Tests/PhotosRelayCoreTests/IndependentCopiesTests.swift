import Foundation
import PhotosRelayCore
import RelayCore
import Testing

@Suite("Independent Photos backups")
struct IndependentCopiesTests {
  @Test func wrongVolumeIsNeverWrittenAndAHealthyProbeRequiresTheSavedIdentity() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    func drive(_ uuid: String) -> AtomicFilesystemDestination {
      AtomicFilesystemDestination(
        id: "primary", name: "Library", rootURL: root, expectedVolumeUUID: "original",
        volumeUUIDProvider: { _ in uuid })
    }
    let other = drive("different")
    let pipe = PhotosRelayPipeline(
      library: MockPhotosLibraryProvider(),
      inventoryStore: try PhotosInventoryStore(path: ":memory:"),
      journal: try PublicationJournal(path: ":memory:"),
      stagingManager: StagingManager(rootURL: root.appendingPathComponent("stage")),
      primaryDestination: other, config: PhotosPipelineConfig(enabled: true))
    await #expect(
      throws: DestinationError.wrongVolumeUUID(expected: "original", actual: "different")
    ) {
      _ = try await pipe.runBoundedBackfill()
    }
    #expect(await pipe.takeUnavailableStorage() == ["primary"])
    await #expect(throws: DestinationError.self) { _ = try await other.checkHealth() }
    #expect(!FileManager.default.fileExists(atPath: root.path))
    let health = try await drive("original").checkHealth()
    #expect(health.isReachable && health.isWritable && health.volumeUUID == "original")
  }

  @Test(
    "A missing primary cannot strand another copy, and a later catch-up skips verified media",
    arguments: [false, true])
  func unavailablePrimary(afterQuietHours: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let fault = FaultInjector(simulateSMBOffline: true)
    let first = AtomicFilesystemDestination(
      id: "primary", name: "Original", rootURL: root.appendingPathComponent("first"),
      faultInjector: fault)
    let other = AtomicFilesystemDestination(
      id: "second", name: "Other", rootURL: root.appendingPathComponent("second"))
    let library = MockPhotosLibraryProvider()
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    func sample(_ id: String, album: String) -> PhotosAssetDescriptor {
      PhotosAssetDescriptor(
        localIdentifier: id, creationDate: now, mediaType: "image", albumNames: [album],
        resources: [
          PhotosResourceDescriptor(
            resourceID: id, kind: .originalPhoto, archivedFilename: "original.jpg",
            originalFilename: "sample.jpg", uti: "public.jpeg")
        ])
    }
    let eligible = sample("sample1", album: "Shared")
    let excluded = sample("sample2", album: "Private")
    for sample in [eligible, excluded] {
      library.upsertAsset(
        sample, componentPayloads: ["original.jpg": Data(sample.localIdentifier.utf8)])
    }
    var config = PhotosPipelineConfig(enabled: true)
    config.excludedAlbumNames = ["Private"]
    let store = try PhotosInventoryStore(path: ":memory:")
    let pipe = PhotosRelayPipeline(
      library: library, inventoryStore: store, journal: try PublicationJournal(path: ":memory:"),
      stagingManager: StagingManager(
        rootURL: root.appendingPathComponent("staging"),
        minFreeBytes: 1_000_000, maxUsageBytes: 100_000_000,
        freeBytesProvider: { _ in 50_000_000_000 }),
      primaryDestination: first, secondaryDestinations: [other], config: config)
    if afterQuietHours {
      // Cover the current hour even across midnight and an hour boundary.
      let hour = Calendar.current.component(.hour, from: Date())
      var throttle = RelayThrottleConfig()
      throttle.pauseOnBatteryPower = false
      throttle.pauseInLowPowerMode = false
      throttle.quietHoursEnabled = true
      throttle.quietHoursStartHour = (hour + 20) % 24
      throttle.quietHoursEndHour = (hour + 4) % 24
      await pipe.updateThrottleConfig(throttle)
      let interrupted = try await pipe.runBoundedBackfill(start: .userInitiated)
      #expect(interrupted.revisionsCreated == 0)
      #expect(interrupted.secondaryDeliveriesSucceeded == 0)
      let snapshot = await pipe.healthSnapshot()
      #expect(snapshot.state == .pausedSchedule)
      let checkpoint = try #require(try store.loadBackfillCheckpoint())
      #expect(checkpoint.cleanlyInterrupted && checkpoint.shouldAutoResume)
      throttle.quietHoursEnabled = false
      await pipe.updateThrottleConfig(throttle)
    }
    let initial = try await pipe.runBoundedBackfill(start: .automatic)
    #expect(try store.loadBackfillCheckpoint() == nil)
    #expect(await pipe.takeUnavailableStorage() == [first.id])
    #expect(await pipe.takeUnavailableStorage().isEmpty)
    #expect(initial.pendingAssets == 1)
    #expect(initial.secondaryDeliveriesSucceeded == 1)
    let revision = try #require(try store.asset(id: eligible.localIdentifier)?.currentRevisionName)
    func delivered(to id: String) throws -> Bool {
      try store.isRevisionDelivered(
        assetID: eligible.localIdentifier, revisionName: revision, destinationID: id)
    }
    #expect(try delivered(to: other.id))
    #expect(try !delivered(to: first.id))
    let repeatLive = try await pipe.processLiveChanges(localIdentifiers: [])
    #expect(await pipe.takeUnavailableStorage() == [first.id])
    #expect(repeatLive.excludedAssets == 1)
    #expect(repeatLive.secondaryDeliveriesSucceeded == 0)
    #expect(
      try await other.readLatestPointer(relativeAssetDir: excluded.relativeArchiveDirectory) == nil)
    await fault.setSimulateSMBOffline(false)
    let recovered = try await pipe.runBoundedBackfill()
    #expect(await pipe.takeUnavailableStorage().isEmpty)
    #expect(recovered.pendingAssets == 0)
    #expect(recovered.secondaryDeliveriesSucceeded == 0)
    #expect(try delivered(to: other.id))
    #expect(try delivered(to: first.id))
    #expect(try store.asset(id: eligible.localIdentifier)?.currentRevisionNumber == 1)
    await fault.setSimulateSMBOffline(true)
    let afterRecovery = try await pipe.processLiveChanges(localIdentifiers: [
      eligible.localIdentifier
    ])
    #expect(afterRecovery.pendingAssets == 0)
    #expect(try delivered(to: first.id))
  }
}
