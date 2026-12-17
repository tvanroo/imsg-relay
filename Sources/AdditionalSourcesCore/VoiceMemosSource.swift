import Foundation
import RelayCore
import SQLite

public struct VoiceMemoMetadata: Codable, Sendable, Equatable {
  public let recordingID: String
  public let title: String
  public let originalFilename: String
  public let recordedAt: Date
  public let durationSeconds: Double?
  public let sha256: String
}

public actor VoiceMemosSource: ManagedPipeline {
  public nonisolated let id = "voice_memos"
  public nonisolated let kind: PipelineKind = .voiceMemos
  public nonisolated let displayName = "Voice Memos -> Archive"

  private let recordingsDirectory: URL
  private let inventoryStore: SourcesInventoryStore
  private let stagingManager: StagingManager
  private let destination: any ArchiveDestination
  private let secondaryDestinations: [any ArchiveDestination]
  private let onEvent: (@Sendable (PipelineEvent) -> Void)?

  private var state: PipelineState = .idle
  private var lastActivityAt: Date?
  private var lastVerifiedDeliveryAt: Date?
  private var lastError: String?

  public init(
    recordingsDirectory: URL,
    inventoryStore: SourcesInventoryStore,
    stagingManager: StagingManager,
    destination: any ArchiveDestination,
    secondaryDestinations: [any ArchiveDestination] = [],
    onEvent: (@Sendable (PipelineEvent) -> Void)? = nil
  ) {
    self.recordingsDirectory = recordingsDirectory
    self.inventoryStore = inventoryStore
    self.stagingManager = stagingManager
    self.destination = destination
    self.secondaryDestinations = secondaryDestinations
    self.onEvent = onEvent
  }

  public func start() async {
    state = .running
    _ = try? await syncOnce()
  }

  public func stop() async {
    state = .idle
  }

  public func handleSystemSleep() async {}

  public func handleSystemWake() async {
    _ = try? await syncOnce()
  }

  public func healthSnapshot() async -> PipelineHealthSnapshot {
    let items = (try? inventoryStore.items(sourceKind: kind)) ?? []
    let verifiedCount = items.filter { $0.status == .verified }.count
    let retainedCount = items.filter { $0.status == .sourceDeletedRetained }.count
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
        "verified": "\(verifiedCount)",
        "retainedDeleted": "\(retainedCount)",
      ]
    )
  }

  public struct SyncResult: Sendable, Equatable {
    public let scanned: Int
    public let revisionsCreated: Int
    public let skippedIdentical: Int
    public let retainedDeleted: Int
  }

  public func syncOnce() async throws -> SyncResult {
    let fm = FileManager.default
    guard fm.fileExists(atPath: recordingsDirectory.path) else {
      state = .permissionDenied
      lastError = "Voice Memos directory not found or inaccessible: \(recordingsDirectory.path)"
      return SyncResult(scanned: 0, revisionsCreated: 0, skippedIdentical: 0, retainedDeleted: 0)
    }

    _ = try await destination.ensureArchiveIdentity()
    let titlesByFilename = Self.loadSQLiteTitles(in: recordingsDirectory)
    let files = try Self.discoverRecordingFiles(in: recordingsDirectory)

    var seenKeys: Set<String> = []
    var created = 0
    var skipped = 0

    for fileURL in files {
      let filename = fileURL.lastPathComponent
      let itemKey = "voice_memo:\(filename)"
      seenKeys.insert(itemKey)

      let audioSha = try DigestUtils.sha256Hex(fileURL: fileURL)
      let attrs = try fm.attributesOfItem(atPath: fileURL.path)
      let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
      let modDate = (attrs[.modificationDate] as? Date) ?? (attrs[.creationDate] as? Date) ?? Date()
      let dbInfo = titlesByFilename[filename]
      let title = dbInfo?.title ?? fileURL.deletingPathExtension().lastPathComponent
      let recordedAt = dbInfo?.recordedAt ?? modDate

      let meta = VoiceMemoMetadata(
        recordingID: filename,
        title: title,
        originalFilename: filename,
        recordedAt: recordedAt,
        durationSeconds: dbInfo?.duration,
        sha256: audioSha
      )

      let metaEnc = JSONEncoder()
      metaEnc.outputFormatting = [.prettyPrinted, .sortedKeys]
      metaEnc.dateEncodingStrategy = .iso8601
      let metaData = try metaEnc.encode(meta)
      let metaSha = DigestUtils.sha256Hex(data: metaData)
      let fingerprint = DigestUtils.sha256Hex(string: "\(audioSha)|\(metaSha)")

      let existing = try inventoryStore.item(key: itemKey)
      let slug = String(DigestUtils.sha256Hex(string: filename).prefix(10))
      let relDir = existing?.relativeDir ?? Self.relativeDirectory(date: recordedAt, slug: slug)

      if let existing,
        existing.status == .verified,
        existing.currentFingerprint == fingerprint,
        let latest = try? await destination.readLatestPointer(relativeAssetDir: relDir),
        latest.revisionFingerprint == fingerprint
      {
        skipped += 1
        continue
      }

      let intentID = UUID().uuidString.lowercased()
      let stageDir = try await stagingManager.prepareDirectory(intentID: intentID)
      defer { stagingManager.cleanupDirectory(intentID: intentID) }

      let archivedAudioName =
        "recording.\(fileURL.pathExtension.isEmpty ? "m4a" : fileURL.pathExtension.lowercased())"
      try fm.copyItem(at: fileURL, to: stageDir.appendingPathComponent(archivedAudioName))
      try metaData.write(to: stageDir.appendingPathComponent("voice-memo.json"), options: .atomic)

      let nextRevNum = (existing?.currentRevisionNumber ?? 0) + 1
      let revName = String(format: "rev-%04d_%@", nextRevNum, String(fingerprint.prefix(8)))

      let components = [
        ManifestComponent(
          role: "voice_memo_audio", filename: archivedAudioName, byteSize: size,
          sha256: audioSha, uti: "public.mpeg-4-audio", originalFilename: filename),
        ManifestComponent(
          role: "voice_memo_metadata", filename: "voice-memo.json",
          byteSize: Int64(metaData.count), sha256: metaSha),
      ]
      let manifest = ArchiveManifest(
        assetID: itemKey,
        revisionName: revName,
        revisionNumber: nextRevNum,
        revisionFingerprint: fingerprint,
        effectiveCreationDate: recordedAt,
        mediaType: "audio",
        title: title,
        sourceNotice: SourceNotice.text(for: "voice_memos"),
        components: components
      )
      try metaEnc.encode(manifest).write(
        to: stageDir.appendingPathComponent("manifest.json"), options: .atomic)

      let staged = StagedRevision(
        assetID: itemKey,
        revisionName: revName,
        revisionNumber: nextRevNum,
        fingerprint: fingerprint,
        directoryURL: stageDir,
        filenames: [archivedAudioName, "voice-memo.json", "manifest.json"],
        manifest: manifest
      )

      let outcome = try await destination.publishRevision(
        staged, relativeAssetDir: relDir, intentID: intentID, journal: nil, faultInjector: nil)
      switch outcome {
      case .published, .alreadyPresentIdentical:
        let ts = outcome.verifiedDate ?? Date()
        try inventoryStore.recordVerified(
          itemKey: itemKey,
          sourceKind: kind,
          relativeDir: relDir,
          revisionName: revName,
          revisionNumber: nextRevNum,
          fingerprint: fingerprint,
          updatedAt: ts
        )
        for sec in secondaryDestinations {
          _ = try? await sec.publishRevision(
            staged, relativeAssetDir: relDir, intentID: "sec-\(intentID)",
            journal: nil, faultInjector: nil)
        }
        lastVerifiedDeliveryAt = ts
        created += 1
        onEvent?(
          PipelineEvent(
            pipelineID: id, level: .relayed, summary: "Archived voice memo \(title) -> \(revName)"))
      case .conflict(_, let reason):
        try inventoryStore.recordConflict(
          itemKey: itemKey, sourceKind: kind, relativeDir: relDir,
          revisionName: revName, revisionNumber: nextRevNum, fingerprint: fingerprint)
        onEvent?(
          PipelineEvent(pipelineID: id, level: .warning, summary: "Voice memo conflict: \(reason)"))
      }
    }

    let retained = try inventoryStore.markMissingRetained(sourceKind: kind, seenKeys: seenKeys)
    state = .running
    lastActivityAt = Date()
    lastError = nil
    return SyncResult(
      scanned: files.count, revisionsCreated: created, skippedIdentical: skipped,
      retainedDeleted: retained)
  }

  private static func discoverRecordingFiles(in root: URL) throws -> [URL] {
    let items = try FileManager.default.contentsOfDirectory(
      at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
    let allowed: Set<String> = ["m4a", "mp4", "aac", "wav", "caf"]
    return
      items
      .filter { allowed.contains($0.pathExtension.lowercased()) }
      .sorted { $0.lastPathComponent < $1.lastPathComponent }
  }

  private struct RecordingDBMeta {
    let title: String
    let recordedAt: Date?
    let duration: Double?
  }

  private static func loadSQLiteTitles(in root: URL) -> [String: RecordingDBMeta] {
    let dbURL = root.appendingPathComponent("CloudRecordings.db")
    guard FileManager.default.fileExists(atPath: dbURL.path),
      let db = try? Connection(dbURL.path, readonly: true)
    else { return [:] }
    try? db.execute("PRAGMA query_only = ON;")

    var result: [String: RecordingDBMeta] = [:]
    guard
      let stmt = try? db.prepare(
        "SELECT ZPATH, ZCUSTOMLABEL, ZDATE, ZDURATION FROM ZCLOUDRECORDING WHERE ZPATH IS NOT NULL"
      )
    else { return [:] }
    for row in stmt {
      guard let zpath = row[0] as? String else { continue }
      let filename = URL(fileURLWithPath: zpath).lastPathComponent
      let label = (row[1] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
      let appleDate = (row[2] as? Double).map { Date(timeIntervalSinceReferenceDate: $0) }
      let dur = row[3] as? Double
      if let label, !label.isEmpty {
        result[filename] = RecordingDBMeta(title: label, recordedAt: appleDate, duration: dur)
      }
    }
    return result
  }

  private static func relativeDirectory(date: Date, slug: String) -> String {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
    let c = cal.dateComponents([.year, .month, .day], from: date)
    let y = String(format: "%04d", c.year ?? 1970)
    let m = String(format: "%02d", c.month ?? 1)
    let d = String(format: "%02d", c.day ?? 1)
    return "voice-memos/\(y)/\(m)/\(y)-\(m)-\(d)_\(slug)"
  }
}

extension PublishOutcome {
  fileprivate var verifiedDate: Date? {
    if case .published(_, let date) = self { return date }
    return nil
  }
}
