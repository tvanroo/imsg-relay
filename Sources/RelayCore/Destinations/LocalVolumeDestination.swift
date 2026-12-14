import Foundation

/// Wraps `AtomicFilesystemDestination` for local/external APFS volumes with
/// mandatory volume UUID verification so an unplugged external drive never falls back
/// to writing inside an empty local `/Volumes/<name>` mountpoint.
public final class LocalVolumeDestination: ArchiveDestination, @unchecked Sendable {
  private let inner: AtomicFilesystemDestination
  public let expectedVolumeUUID: String

  public var id: String { inner.id }
  public var name: String { inner.name }
  public var kind: DestinationKind { .localVolume }
  public var rootURL: URL { inner.rootURL }

  public init(
    id: String,
    name: String,
    rootURL: URL,
    expectedVolumeUUID: String,
    faultInjector: FaultInjector? = nil,
    volumeUUIDProvider: (@Sendable (URL) -> String?)? = nil
  ) {
    self.expectedVolumeUUID = expectedVolumeUUID
    self.inner = AtomicFilesystemDestination(
      id: id,
      name: name,
      kind: .localVolume,
      rootURL: rootURL,
      requireNetworkFilesystem: false,
      expectedVolumeUUID: expectedVolumeUUID,
      faultInjector: faultInjector,
      volumeUUIDProvider: volumeUUIDProvider
    )
  }

  public func checkHealth() async throws -> DestinationHealth {
    guard !expectedVolumeUUID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw DestinationError.invalidConfiguration(
        "Local volume destination '\(name)' requires expectedVolumeUUID.")
    }
    return try await inner.checkHealth()
  }

  public func ensureArchiveIdentity() async throws -> ArchiveIdentity {
    _ = try await checkHealth()
    return try await inner.ensureArchiveIdentity()
  }

  public func publishRevision(
    _ staged: StagedRevision,
    relativeAssetDir: String,
    intentID: String,
    journal: PublicationJournal?,
    faultInjector: FaultInjector?
  ) async throws -> PublishOutcome {
    _ = try await checkHealth()
    return try await inner.publishRevision(
      staged,
      relativeAssetDir: relativeAssetDir,
      intentID: intentID,
      journal: journal,
      faultInjector: faultInjector
    )
  }

  public func readLatestPointer(relativeAssetDir: String) async throws -> LatestPointer? {
    try await inner.readLatestPointer(relativeAssetDir: relativeAssetDir)
  }

  public func verifyRevision(relativeAssetDir: String, revisionName: String) async throws
    -> RevisionVerificationResult
  {
    try await inner.verifyRevision(relativeAssetDir: relativeAssetDir, revisionName: revisionName)
  }

  public func listAssetDirectories() async throws -> [String] {
    try await inner.listAssetDirectories()
  }

  public func restoreRevision(relativeAssetDir: String, revisionName: String, to localDir: URL)
    async throws
  {
    try await inner.restoreRevision(
      relativeAssetDir: relativeAssetDir, revisionName: revisionName, to: localDir)
  }

  public func cleanupTemp(relativeAssetDir: String, intentID: String) async {
    await inner.cleanupTemp(relativeAssetDir: relativeAssetDir, intentID: intentID)
  }
}
