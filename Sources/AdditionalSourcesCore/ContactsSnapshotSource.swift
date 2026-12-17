import Foundation
import IMsgRelayCore
import RelayCore

#if os(macOS)
  @preconcurrency import Contacts
#endif

public struct ContactSnapshotEntry: Codable, Sendable, Equatable {
  public let identifier: String
  public let fullName: String?
  public let givenName: String?
  public let familyName: String?
  public let phones: [String]
  public let emails: [String]

  public init(from rec: AppleContactRecord) {
    self.identifier = rec.identifier
    self.fullName = rec.fullName
    self.givenName = rec.givenName
    self.familyName = rec.familyName
    self.phones = rec.phones
    self.emails = rec.emails
  }
}

public protocol ContactsSnapshotProviding: Sendable {
  func authorizationGranted() -> Bool
  func exportCanonicalContacts() throws -> (records: [AppleContactRecord], vcardData: Data)
}

#if os(macOS)
  public struct LiveAppleContactsSnapshotProvider: ContactsSnapshotProviding {
    public let defaultRegion: String

    public init(defaultRegion: String = "US") {
      self.defaultRegion = defaultRegion
    }

    public func authorizationGranted() -> Bool {
      CNContactStore.authorizationStatus(for: .contacts) == .authorized
    }

    public func exportCanonicalContacts() throws -> (records: [AppleContactRecord], vcardData: Data)
    {
      let writer = LiveAppleContactsWriter()
      let records = try writer.listContacts(defaultRegion: defaultRegion)
        .sorted { ($0.fullName ?? "", $0.identifier) < ($1.fullName ?? "", $1.identifier) }

      let store = CNContactStore()
      let vcardKeys = [CNContactVCardSerialization.descriptorForRequiredKeys()]
      let request = CNContactFetchRequest(keysToFetch: vcardKeys)
      var cnContacts: [CNContact] = []
      try store.enumerateContacts(with: request) { contact, _ in
        cnContacts.append(contact)
      }
      cnContacts.sort { $0.identifier < $1.identifier }
      let vcardData = try CNContactVCardSerialization.data(with: cnContacts)
      return (records, vcardData)
    }
  }
#endif

public struct InMemoryContactsSnapshotProvider: ContactsSnapshotProviding {
  private let granted: Bool
  private let records: [AppleContactRecord]

  public init(granted: Bool = true, records: [AppleContactRecord]) {
    self.granted = granted
    self.records = records
  }

  public func authorizationGranted() -> Bool {
    granted
  }

  public func exportCanonicalContacts() throws -> (records: [AppleContactRecord], vcardData: Data) {
    let sorted = records.sorted {
      ($0.fullName ?? "", $0.identifier) < ($1.fullName ?? "", $1.identifier)
    }
    var vcards: [String] = []
    for c in sorted {
      var lines = ["BEGIN:VCARD", "VERSION:3.0", "FN:\(c.fullName ?? "")"]
      for p in c.phones { lines.append("TEL:\(p)") }
      for e in c.emails { lines.append("EMAIL:\(e)") }
      lines.append("END:VCARD")
      vcards.append(lines.joined(separator: "\r\n"))
    }
    return (sorted, Data((vcards.joined(separator: "\r\n") + "\r\n").utf8))
  }
}

public actor ContactsSnapshotSource: ManagedPipeline {
  public nonisolated let id = "contacts_snapshot"
  public nonisolated let kind: PipelineKind = .contactsSnapshot
  public nonisolated let displayName = "Apple Contacts -> Snapshot"

  private let provider: any ContactsSnapshotProviding
  private let inventoryStore: SourcesInventoryStore
  private let stagingManager: StagingManager
  private let destination: any ArchiveDestination
  private let secondaryDestinations: [any ArchiveDestination]
  private let intervalHours: Int
  private let onEvent: (@Sendable (PipelineEvent) -> Void)?

  private var state: PipelineState = .idle
  private var loopTask: Task<Void, Never>?
  private var lastActivityAt: Date?
  private var lastVerifiedDeliveryAt: Date?
  private var lastError: String?

  public init(
    provider: any ContactsSnapshotProviding,
    inventoryStore: SourcesInventoryStore,
    stagingManager: StagingManager,
    destination: any ArchiveDestination,
    secondaryDestinations: [any ArchiveDestination] = [],
    intervalHours: Int = 24,
    onEvent: (@Sendable (PipelineEvent) -> Void)? = nil
  ) {
    self.provider = provider
    self.inventoryStore = inventoryStore
    self.stagingManager = stagingManager
    self.destination = destination
    self.secondaryDestinations = secondaryDestinations
    self.intervalHours = max(1, intervalHours)
    self.onEvent = onEvent
  }

  public func start() async {
    state = .running
    _ = try? await snapshotNow()
    loopTask?.cancel()
    let sleepNs = UInt64(intervalHours) * 3600 * 1_000_000_000
    loopTask = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: sleepNs)
        guard let self else { return }
        _ = try? await self.snapshotNow()
      }
    }
  }

  public func stop() async {
    loopTask?.cancel()
    loopTask = nil
    state = .idle
  }

  public func handleSystemSleep() async {}

  public func handleSystemWake() async {
    _ = try? await snapshotNow()
  }

  public func healthSnapshot() async -> PipelineHealthSnapshot {
    let rec = try? inventoryStore.item(key: "contacts_snapshot:latest")
    return PipelineHealthSnapshot(
      id: id,
      kind: kind,
      displayName: displayName,
      state: state,
      lastActivityAt: lastActivityAt,
      lastVerifiedDeliveryAt: lastVerifiedDeliveryAt,
      pendingCount: 0,
      errorMessage: lastError,
      metrics: [
        "currentRevision": rec?.currentRevisionName ?? "none"
      ]
    )
  }

  public struct SnapshotResult: Sendable, Equatable {
    public let contactCount: Int
    public let createdNewRevision: Bool
    public let revisionName: String
  }

  public func snapshotNow() async throws -> SnapshotResult {
    guard provider.authorizationGranted() else {
      state = .permissionDenied
      lastError = "Apple Contacts access not authorized."
      throw DestinationError.invalidConfiguration(lastError ?? "Contacts denied")
    }

    _ = try await destination.ensureArchiveIdentity()
    let (records, vcardData) = try provider.exportCanonicalContacts()

    let entries = records.map(ContactSnapshotEntry.init(from:))
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    enc.dateEncodingStrategy = .iso8601
    let jsonData = try enc.encode(entries)

    let vcfSha = DigestUtils.sha256Hex(data: vcardData)
    let jsonSha = DigestUtils.sha256Hex(data: jsonData)
    let fingerprint = DigestUtils.sha256Hex(string: "\(vcfSha)|\(jsonSha)")

    let itemKey = "contacts_snapshot:latest"
    let relDir = "contacts-snapshots/address-book"
    let existing = try inventoryStore.item(key: itemKey)

    if let existing,
      existing.status == .verified,
      existing.currentFingerprint == fingerprint,
      let latest = try? await destination.readLatestPointer(relativeAssetDir: relDir),
      latest.revisionFingerprint == fingerprint
    {
      state = .running
      lastActivityAt = Date()
      lastError = nil
      return SnapshotResult(
        contactCount: records.count,
        createdNewRevision: false,
        revisionName: existing.currentRevisionName
      )
    }

    let intentID = UUID().uuidString.lowercased()
    let stageDir = try await stagingManager.prepareDirectory(intentID: intentID)
    defer { stagingManager.cleanupDirectory(intentID: intentID) }

    try vcardData.write(to: stageDir.appendingPathComponent("contacts.vcf"), options: .atomic)
    try jsonData.write(to: stageDir.appendingPathComponent("contacts.json"), options: .atomic)

    let nextRevNum = (existing?.currentRevisionNumber ?? 0) + 1
    let revName = String(format: "rev-%04d_%@", nextRevNum, String(fingerprint.prefix(8)))

    let manifest = ArchiveManifest(
      assetID: itemKey,
      revisionName: revName,
      revisionNumber: nextRevNum,
      revisionFingerprint: fingerprint,
      effectiveCreationDate: Date(),
      mediaType: "contacts_snapshot",
      title: "Apple Contacts Snapshot (\(records.count) contacts)",
      sourceNotice: SourceNotice.text(for: "contacts"),
      components: [
        ManifestComponent(
          role: "contacts_vcard", filename: "contacts.vcf",
          byteSize: Int64(vcardData.count), sha256: vcfSha, uti: "public.vcard"),
        ManifestComponent(
          role: "contacts_json", filename: "contacts.json",
          byteSize: Int64(jsonData.count), sha256: jsonSha, uti: "public.json"),
      ]
    )
    try enc.encode(manifest).write(
      to: stageDir.appendingPathComponent("manifest.json"), options: .atomic)

    let staged = StagedRevision(
      assetID: itemKey,
      revisionName: revName,
      revisionNumber: nextRevNum,
      fingerprint: fingerprint,
      directoryURL: stageDir,
      filenames: ["contacts.vcf", "contacts.json", "manifest.json"],
      manifest: manifest
    )

    let outcome = try await destination.publishRevision(
      staged, relativeAssetDir: relDir, intentID: intentID, journal: nil, faultInjector: nil)
    switch outcome {
    case .published, .alreadyPresentIdentical:
      let now = Date()
      try inventoryStore.recordVerified(
        itemKey: itemKey,
        sourceKind: kind,
        relativeDir: relDir,
        revisionName: revName,
        revisionNumber: nextRevNum,
        fingerprint: fingerprint,
        updatedAt: now
      )
      for sec in secondaryDestinations {
        _ = try? await sec.publishRevision(
          staged, relativeAssetDir: relDir, intentID: "sec-\(intentID)",
          journal: nil, faultInjector: nil)
      }
      state = .running
      lastActivityAt = now
      lastVerifiedDeliveryAt = now
      lastError = nil
      onEvent?(
        PipelineEvent(
          pipelineID: id, level: .relayed,
          summary: "Contacts snapshot (\(records.count) contacts) -> \(revName)"))
      return SnapshotResult(
        contactCount: records.count,
        createdNewRevision: true,
        revisionName: revName
      )
    case .conflict(_, let reason):
      try inventoryStore.recordConflict(
        itemKey: itemKey, sourceKind: kind, relativeDir: relDir,
        revisionName: revName, revisionNumber: nextRevNum, fingerprint: fingerprint)
      throw DestinationError.verificationFailed(reason)
    }
  }
}

extension InMemoryContactsSnapshotProvider: ContactsReadProviding {
  public func assistantContacts(
    identifiers: Set<String>?, limit: Int, deadline: ContinuousClock.Instant
  ) throws -> [AppleContactRecord] {
    guard granted else { return [] }
    return Array(
      records.lazy.filter { identifiers?.contains($0.identifier) != false }.prefix(max(0, limit)))
  }
}
