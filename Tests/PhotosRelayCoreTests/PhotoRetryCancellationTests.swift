import Foundation
import PhotosRelayCore
import RelayCore
import Testing

@Suite("Photos publish retry cancellation")
struct PhotoRetryCancellationTests {
  @Test(
    "A stop or a manual pause at the retry delay prevents the next write",
    arguments: [false, true], [false, true])
  func interruptedRetry(simulated: Bool, pause: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let library = MockPhotosLibraryProvider()
    let asset = PhotosAssetDescriptor(
      localIdentifier: "sample", creationDate: Date(timeIntervalSince1970: 1_700_000_000),
      mediaType: "image", albumNames: [],
      resources: [
        PhotosResourceDescriptor(
          resourceID: "sample", kind: .originalPhoto, archivedFilename: "original.jpg",
          originalFilename: "sample.jpg", uti: "public.jpeg")
      ])
    library.upsertAsset(asset, componentPayloads: ["original.jpg": Data("sample".utf8)])
    let store = try PhotosInventoryStore(path: ":memory:")
    let destination = InterruptedDestination(simulated: simulated)
    var throttle = RelayThrottleConfig()
    throttle.pauseOnBatteryPower = false
    throttle.pauseInLowPowerMode = false
    throttle.quietHoursEnabled = false
    throttle.maxRetryAttempts = 2
    let pipe = PhotosRelayPipeline(
      library: library, inventoryStore: store, journal: try PublicationJournal(path: ":memory:"),
      stagingManager: StagingManager(
        rootURL: root, freeBytesProvider: { _ in 50_000_000_000 }),
      primaryDestination: destination, config: PhotosPipelineConfig(enabled: true),
      throttleConfig: throttle, retryDelaySeconds: 0.01)
    await destination.interruptOnCleanup { [weak pipe] in
      if pause {
        await pipe?.setUserPaused(true)
      } else {
        withUnsafeCurrentTask { $0?.cancel() }
      }
    }

    // The child task isolates cancellation from the test runner.
    let worker = Task { try await pipe.runBoundedBackfill(start: .userInitiated) }
    await #expect(throws: CancellationError.self) { _ = try await worker.value }
    #expect(await destination.attempts == 1)
    #expect(try store.asset(id: asset.localIdentifier)?.currentRevisionName == nil)
    let checkpoint = try #require(try store.loadBackfillCheckpoint())
    #expect(checkpoint.cleanlyInterrupted)
    let snapshot = await pipe.healthSnapshot()
    #expect(snapshot.state == (pause ? .paused : .idle))

    await pipe.setUserPaused(false)
    let resumed = try await pipe.runBoundedBackfill(start: .userInitiated)
    #expect(resumed.revisionsCreated == 1)
    #expect(await destination.attempts == 2)
    #expect(try store.loadBackfillCheckpoint() == nil)
  }
}

private actor InterruptedDestination: ArchiveDestination {
  let id = "test-storage"
  let name = "Test storage"
  let kind = DestinationKind.localVolume
  let simulated: Bool
  private(set) var attempts = 0
  private var interrupt: (@Sendable () async -> Void)?

  init(simulated: Bool) { self.simulated = simulated }

  func interruptOnCleanup(_ action: @escaping @Sendable () async -> Void) {
    interrupt = action
  }

  func publishRevision(
    _ staged: StagedRevision, relativeAssetDir: String, intentID: String,
    journal: PublicationJournal?, faultInjector: FaultInjector?
  ) async throws -> PublishOutcome {
    attempts += 1
    if attempts == 1 {
      if simulated { throw SimulatedFaultError.disconnectedMidCopy(filename: "sample.jpg") }
      throw DestinationError.disconnectedMidCopy("test disconnect")
    }
    return .published(revisionName: staged.revisionName, verifiedAt: Date())
  }

  func cleanupTemp(relativeAssetDir: String, intentID: String) async {
    // The worker cleans the failed attempt immediately before the retry sleep.
    // Trigger once at this boundary without racing the clock or the resumed run.
    let action = interrupt
    interrupt = nil
    await action?()
  }

  func checkHealth() async throws -> DestinationHealth {
    DestinationHealth(isReachable: true, isWritable: true, detail: "Ready")
  }

  func ensureArchiveIdentity() async throws -> ArchiveIdentity { ArchiveIdentity() }
  func readLatestPointer(relativeAssetDir: String) async throws -> LatestPointer? { nil }
  func listAssetDirectories() async throws -> [String] { [] }

  func verifyRevision(relativeAssetDir: String, revisionName: String) async throws
    -> RevisionVerificationResult
  {
    RevisionVerificationResult(verified: false)
  }

  func restoreRevision(relativeAssetDir: String, revisionName: String, to localDir: URL)
    async throws
  {
    throw DestinationError.invalidConfiguration("Restore is not part of this fixture.")
  }
}
