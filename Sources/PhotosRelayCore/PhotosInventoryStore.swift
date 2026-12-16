import Foundation
import RelayCore
import SQLite

public struct PhotosAssetRecord: Codable, Sendable, Equatable {
  public let assetID: String
  public let relativeAssetDir: String
  public let creationDate: Date
  public let mediaType: String
  public let status: PhotosAssetStatus
  public let pendingReason: PendingReason?
  public let exclusionReason: String?
  public let conflictReason: String?
  public let missingComponents: [String]
  public let currentRevisionName: String?
  public let currentRevisionNumber: Int
  public let currentFingerprint: String?
  public let discoveredAt: Date
  public let lastSeenAt: Date
  public let lastVerifiedAt: Date?
}

public struct PendingAssetSummary: Codable, Sendable, Equatable {
  public let assetID: String
  public let creationDate: Date
  public let discoveredAt: Date
  public let reason: PendingReason?
  public let missingComponents: [String]
}

public struct MissingComponentReport: Codable, Sendable, Equatable {
  public let assetID: String
  public let components: [String]
  public let reason: String
}

public struct PhotosInventoryCounts: Codable, Sendable, Equatable {
  public let totalBaseline: Int
  public let discoveredCount: Int
  public let pendingCount: Int
  public let verifiedCount: Int
  public let excludedCount: Int
  public let conflictCount: Int
  public let sourceDeletedRetainedCount: Int
  public let lastVerifiedDeliveryAt: Date?

  public init(
    totalBaseline: Int = 0,
    discoveredCount: Int = 0,
    pendingCount: Int = 0,
    verifiedCount: Int = 0,
    excludedCount: Int = 0,
    conflictCount: Int = 0,
    sourceDeletedRetainedCount: Int = 0,
    lastVerifiedDeliveryAt: Date? = nil
  ) {
    self.totalBaseline = totalBaseline
    self.discoveredCount = discoveredCount
    self.pendingCount = pendingCount
    self.verifiedCount = verifiedCount
    self.excludedCount = excludedCount
    self.conflictCount = conflictCount
    self.sourceDeletedRetainedCount = sourceDeletedRetainedCount
    self.lastVerifiedDeliveryAt = lastVerifiedDeliveryAt
  }

  public var accountedTotal: Int {
    discoveredCount + pendingCount + verifiedCount + excludedCount + conflictCount
      + sourceDeletedRetainedCount
  }
}

public struct PhotosBackfillCheckpoint: Codable, Sendable, Equatable {
  public var cursorOffset: Int
  public var startedAt: Date
  public var updatedAt: Date
  public var cleanlyInterrupted: Bool
  public var consecutiveUncleanStarts: Int
  public var processedCount: Int

  public var shouldAutoResume: Bool {
    cleanlyInterrupted || consecutiveUncleanStarts < 3
  }
}

public final class PhotosInventoryStore: @unchecked Sendable {
  private let db: Connection
  private let queue = DispatchQueue(label: "com.mac-relay.photos-inventory")

  public init(path: String = RelayCorePaths.photosDatabase.path) throws {
    if path != ":memory:" {
      let url = URL(fileURLWithPath: path)
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true
      )
    }
    self.db = try Connection(path)
    self.db.busyTimeout = 5
    try migrate()
  }

  private func migrate() throws {
    try queue.sync {
      try db.execute(
        """
        PRAGMA journal_mode = WAL;
        PRAGMA synchronous = NORMAL;

        CREATE TABLE IF NOT EXISTS assets (
          asset_id TEXT PRIMARY KEY,
          relative_asset_dir TEXT NOT NULL,
          creation_date REAL NOT NULL,
          media_type TEXT NOT NULL,
          status TEXT NOT NULL,
          pending_reason TEXT,
          exclusion_reason TEXT,
          conflict_reason TEXT,
          missing_components_json TEXT,
          current_revision_name TEXT,
          current_revision_number INTEGER NOT NULL DEFAULT 0,
          current_fingerprint TEXT,
          discovered_at REAL NOT NULL,
          last_seen_at REAL NOT NULL,
          last_verified_at REAL
        );

        CREATE INDEX IF NOT EXISTS idx_assets_status ON assets(status);

        CREATE TABLE IF NOT EXISTS revisions (
          revision_id TEXT PRIMARY KEY,
          asset_id TEXT NOT NULL,
          revision_number INTEGER NOT NULL,
          revision_name TEXT NOT NULL,
          fingerprint TEXT NOT NULL,
          manifest_json TEXT NOT NULL,
          created_at REAL NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_revisions_asset ON revisions(asset_id, revision_number);

        CREATE TABLE IF NOT EXISTS components (
          component_id TEXT PRIMARY KEY,
          revision_id TEXT NOT NULL,
          role TEXT NOT NULL,
          filename TEXT NOT NULL,
          byte_size INTEGER NOT NULL,
          sha256 TEXT NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_original_digest ON components(sha256)
          WHERE role IN ('original_photo', 'original_video');

        CREATE TABLE IF NOT EXISTS destination_deliveries (
          delivery_id TEXT PRIMARY KEY,
          asset_id TEXT NOT NULL,
          revision_id TEXT NOT NULL,
          revision_name TEXT NOT NULL,
          destination_id TEXT NOT NULL,
          status TEXT NOT NULL,
          verified_at REAL,
          error_message TEXT
        );

        CREATE INDEX IF NOT EXISTS idx_deliveries_asset_dest
          ON destination_deliveries(asset_id, destination_id);

        CREATE TABLE IF NOT EXISTS reconciliation_runs (
          run_id TEXT PRIMARY KEY,
          ran_at REAL NOT NULL,
          total_baseline INTEGER NOT NULL,
          verified_count INTEGER NOT NULL,
          pending_count INTEGER NOT NULL,
          excluded_count INTEGER NOT NULL,
          conflict_count INTEGER NOT NULL,
          source_deleted_retained_count INTEGER NOT NULL,
          report_json TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS backfill_checkpoint (
          id INTEGER PRIMARY KEY CHECK (id = 1),
          cursor_offset INTEGER NOT NULL,
          started_at REAL NOT NULL,
          updated_at REAL NOT NULL,
          cleanly_interrupted INTEGER NOT NULL DEFAULT 0,
          consecutive_unclean_starts INTEGER NOT NULL DEFAULT 0,
          processed_count INTEGER NOT NULL DEFAULT 0
        );
        """)
    }
  }

  public func upsertDiscoveredAsset(
    _ asset: PhotosAssetDescriptor,
    exclusionReason: String? = nil,
    now: Date = Date()
  ) throws {
    let nowEpoch = now.timeIntervalSince1970
    try queue.sync {
      let existing = try fetchAssetRow(assetID: asset.localIdentifier)
      if let existing {
        // Keep existing verified/pending/conflict revision state, only update exclusion if now excluded
        let nextStatus: PhotosAssetStatus
        let nextExclusion: String?
        if let exclusionReason {
          if existing.status == .verified || existing.status == .conflict {
            nextStatus = existing.status
            nextExclusion = exclusionReason
          } else {
            nextStatus = .excluded
            nextExclusion = exclusionReason
          }
        } else {
          nextStatus = existing.status == .sourceDeletedRetained ? .pending : existing.status
          nextExclusion = nil
        }

        _ = try db.run(
          """
          UPDATE assets
          SET relative_asset_dir = ?, creation_date = ?, media_type = ?,
              status = ?, exclusion_reason = ?, last_seen_at = ?
          WHERE asset_id = ?
          """,
          asset.relativeArchiveDirectory,
          asset.creationDate.timeIntervalSince1970,
          asset.mediaType,
          nextStatus.rawValue,
          nextExclusion,
          nowEpoch,
          asset.localIdentifier
        )
      } else {
        let initialStatus: PhotosAssetStatus = exclusionReason != nil ? .excluded : .discovered
        let pendingReason: String? =
          exclusionReason != nil ? nil : PendingReason.notYetExported.rawValue
        _ = try db.run(
          """
          INSERT INTO assets(
            asset_id, relative_asset_dir, creation_date, media_type, status,
            pending_reason, exclusion_reason, missing_components_json,
            current_revision_number, discovered_at, last_seen_at
          ) VALUES(?, ?, ?, ?, ?, ?, ?, '[]', 0, ?, ?)
          """,
          asset.localIdentifier,
          asset.relativeArchiveDirectory,
          asset.creationDate.timeIntervalSince1970,
          asset.mediaType,
          initialStatus.rawValue,
          pendingReason,
          exclusionReason,
          nowEpoch,
          nowEpoch
        )
      }
    }
  }

  public func markMissingAssetsRetained(seenAssetIDs: Set<String>) throws -> Int {
    try queue.sync {
      var updated = 0
      let stmt = try db.prepare(
        "SELECT asset_id, status FROM assets WHERE status IN ('verified', 'conflict', 'source_deleted_retained')"
      )
      var toRetain: [String] = []
      for row in stmt {
        if let aid = row[0] as? String,
          let status = row[1] as? String,
          status != PhotosAssetStatus.sourceDeletedRetained.rawValue,
          !seenAssetIDs.contains(aid)
        {
          toRetain.append(aid)
        }
      }
      for aid in toRetain {
        _ = try db.run(
          "UPDATE assets SET status = ? WHERE asset_id = ?",
          PhotosAssetStatus.sourceDeletedRetained.rawValue,
          aid
        )
        updated += 1
      }
      return updated
    }
  }

  public func recordVerifiedRevision(
    assetID: String,
    relativeAssetDir: String,
    manifest: ArchiveManifest,
    destinationID: String,
    verifiedAt: Date = Date()
  ) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    let manifestData = try encoder.encode(manifest)
    let manifestJSON = String(data: manifestData, encoding: .utf8) ?? "{}"
    let revID = "\(assetID)|\(manifest.revisionName)"
    let deliveryID = "\(revID)|\(destinationID)"
    let verifiedEpoch = verifiedAt.timeIntervalSince1970

    try queue.sync {
      try db.transaction {
        _ = try db.run(
          """
          INSERT OR REPLACE INTO revisions(
            revision_id, asset_id, revision_number, revision_name, fingerprint, manifest_json, created_at
          ) VALUES(?, ?, ?, ?, ?, ?, ?)
          """,
          revID,
          assetID,
          manifest.revisionNumber,
          manifest.revisionName,
          manifest.revisionFingerprint,
          manifestJSON,
          verifiedEpoch
        )

        for comp in manifest.components {
          let compID = "\(revID)|\(comp.filename)"
          _ = try db.run(
            """
            INSERT OR REPLACE INTO components(
              component_id, revision_id, role, filename, byte_size, sha256
            ) VALUES(?, ?, ?, ?, ?, ?)
            """,
            compID,
            revID,
            comp.role,
            comp.filename,
            comp.byteSize,
            comp.sha256
          )
        }

        _ = try db.run(
          """
          INSERT OR REPLACE INTO destination_deliveries(
            delivery_id, asset_id, revision_id, revision_name, destination_id, status, verified_at, error_message
          ) VALUES(?, ?, ?, ?, ?, 'verified', ?, NULL)
          """,
          deliveryID,
          assetID,
          revID,
          manifest.revisionName,
          destinationID,
          verifiedEpoch
        )

        _ = try db.run(
          """
          UPDATE assets
          SET relative_asset_dir = ?, status = 'verified',
              pending_reason = NULL, conflict_reason = NULL, missing_components_json = '[]',
              current_revision_name = ?, current_revision_number = ?, current_fingerprint = ?,
              last_verified_at = ?
          WHERE asset_id = ?
          """,
          relativeAssetDir,
          manifest.revisionName,
          manifest.revisionNumber,
          manifest.revisionFingerprint,
          verifiedEpoch,
          assetID
        )
      }
    }
  }

  public func recordDeliveryStatus(
    assetID: String,
    revisionName: String,
    destinationID: String,
    status: String,
    verifiedAt: Date? = nil,
    errorMessage: String? = nil
  ) throws {
    let revID = "\(assetID)|\(revisionName)"
    let deliveryID = "\(revID)|\(destinationID)"
    _ = try queue.sync {
      try db.run(
        """
        INSERT OR REPLACE INTO destination_deliveries(
          delivery_id, asset_id, revision_id, revision_name, destination_id, status, verified_at, error_message
        ) VALUES(?, ?, ?, ?, ?, ?, ?, ?)
        """,
        deliveryID,
        assetID,
        revID,
        revisionName,
        destinationID,
        status,
        verifiedAt?.timeIntervalSince1970,
        errorMessage
      )
    }
  }

  /// A second server may hold the same original under a different remote ID.
  /// Consult the Mac Relay inventory, including retained revisions, before
  /// importing another copy into Photos. Never infer a metadata sync pairing.
  func hasVerifiedOriginal(sha256: String) throws -> Bool {
    try queue.sync {
      try db.scalar(
        """
        SELECT 1 FROM components
        WHERE sha256 = ? AND role IN ('original_photo', 'original_video') LIMIT 1
        """, sha256) != nil
    }
  }

  public func isRevisionDelivered(assetID: String, revisionName: String, destinationID: String)
    throws -> Bool
  {
    try queue.sync {
      let count =
        try db.scalar(
          """
          SELECT COUNT(*) FROM destination_deliveries
          WHERE asset_id = ? AND revision_name = ? AND destination_id = ? AND status = 'verified'
          """,
          assetID,
          revisionName,
          destinationID
        ) as? Int64 ?? 0
      return count > 0
    }
  }

  public func recordPending(
    assetID: String,
    reason: PendingReason,
    missingComponents: [String] = []
  ) throws {
    let data = try JSONEncoder().encode(missingComponents)
    let json = String(data: data, encoding: .utf8) ?? "[]"
    _ = try queue.sync {
      try db.run(
        """
        UPDATE assets
        SET status = 'pending', pending_reason = ?, missing_components_json = ?
        WHERE asset_id = ?
        """,
        reason.rawValue,
        json,
        assetID
      )
    }
  }

  public func recordConflict(assetID: String, reason: String) throws {
    _ = try queue.sync {
      try db.run(
        """
        UPDATE assets
        SET status = 'conflict', conflict_reason = ?
        WHERE asset_id = ?
        """,
        reason,
        assetID
      )
    }
  }

  public func recordExcluded(assetID: String, reason: String) throws {
    _ = try queue.sync {
      try db.run(
        """
        UPDATE assets
        SET status = 'excluded', exclusion_reason = ?, pending_reason = NULL
        WHERE asset_id = ?
        """,
        reason,
        assetID
      )
    }
  }

  public func asset(id assetID: String) throws -> PhotosAssetRecord? {
    try queue.sync {
      try fetchAssetRow(assetID: assetID)
    }
  }

  public func allAssets() throws -> [PhotosAssetRecord] {
    try queue.sync {
      let stmt = try db.prepare(
        """
        SELECT asset_id, relative_asset_dir, creation_date, media_type, status,
               pending_reason, exclusion_reason, conflict_reason, missing_components_json,
               current_revision_name, current_revision_number, current_fingerprint,
               discovered_at, last_seen_at, last_verified_at
        FROM assets
        ORDER BY creation_date ASC, asset_id ASC
        """
      )
      var list: [PhotosAssetRecord] = []
      for row in stmt {
        if let rec = parseAssetRow(row) {
          list.append(rec)
        }
      }
      return list
    }
  }

  public func verifiedAssets() throws -> [PhotosAssetRecord] {
    try allAssets().filter { $0.status == .verified || $0.status == .sourceDeletedRetained }
  }

  public func countsSummary() throws -> PhotosInventoryCounts {
    try queue.sync {
      func countFor(_ status: PhotosAssetStatus) throws -> Int {
        Int(
          try db.scalar("SELECT COUNT(*) FROM assets WHERE status = ?", status.rawValue) as? Int64
            ?? 0)
      }
      let total = Int(try db.scalar("SELECT COUNT(*) FROM assets") as? Int64 ?? 0)
      let lastVerifiedEpoch = try db.scalar("SELECT MAX(last_verified_at) FROM assets") as? Double
      return PhotosInventoryCounts(
        totalBaseline: total,
        discoveredCount: try countFor(.discovered),
        pendingCount: try countFor(.pending),
        verifiedCount: try countFor(.verified),
        excludedCount: try countFor(.excluded),
        conflictCount: try countFor(.conflict),
        sourceDeletedRetainedCount: try countFor(.sourceDeletedRetained),
        lastVerifiedDeliveryAt: lastVerifiedEpoch.map { Date(timeIntervalSince1970: $0) }
      )
    }
  }

  public func oldestPendingItem() throws -> PendingAssetSummary? {
    try queue.sync {
      let stmt = try db.prepare(
        """
        SELECT asset_id, creation_date, discovered_at, pending_reason, missing_components_json
        FROM assets
        WHERE status IN ('discovered', 'pending')
        ORDER BY discovered_at ASC, creation_date ASC
        LIMIT 1
        """
      )
      for row in stmt {
        guard let aid = row[0] as? String,
          let creationEpoch = row[1] as? Double,
          let discoveredEpoch = row[2] as? Double
        else { continue }
        let reason = (row[3] as? String).flatMap(PendingReason.init(rawValue:))
        let missingJSON = (row[4] as? String) ?? "[]"
        let missing = (try? JSONDecoder().decode([String].self, from: Data(missingJSON.utf8))) ?? []
        return PendingAssetSummary(
          assetID: aid,
          creationDate: Date(timeIntervalSince1970: creationEpoch),
          discoveredAt: Date(timeIntervalSince1970: discoveredEpoch),
          reason: reason,
          missingComponents: missing
        )
      }
      return nil
    }
  }

  public func missingComponentsBreakdown() throws -> [MissingComponentReport] {
    try queue.sync {
      let stmt = try db.prepare(
        """
        SELECT asset_id, pending_reason, missing_components_json
        FROM assets
        WHERE status IN ('pending', 'discovered')
          AND missing_components_json IS NOT NULL
          AND missing_components_json != '[]'
        ORDER BY creation_date ASC
        """
      )
      var results: [MissingComponentReport] = []
      for row in stmt {
        guard let aid = row[0] as? String else { continue }
        let reason = (row[1] as? String) ?? "unknown"
        let missingJSON = (row[2] as? String) ?? "[]"
        let missing = (try? JSONDecoder().decode([String].self, from: Data(missingJSON.utf8))) ?? []
        if !missing.isEmpty {
          results.append(MissingComponentReport(assetID: aid, components: missing, reason: reason))
        }
      }
      return results
    }
  }

  public func saveBackfillCheckpoint(_ cp: PhotosBackfillCheckpoint) throws {
    _ = try queue.sync {
      try db.run(
        """
        INSERT OR REPLACE INTO backfill_checkpoint(
          id, cursor_offset, started_at, updated_at, cleanly_interrupted, consecutive_unclean_starts, processed_count
        ) VALUES(1, ?, ?, ?, ?, ?, ?)
        """,
        cp.cursorOffset,
        cp.startedAt.timeIntervalSince1970,
        cp.updatedAt.timeIntervalSince1970,
        cp.cleanlyInterrupted ? 1 : 0,
        cp.consecutiveUncleanStarts,
        cp.processedCount
      )
    }
  }

  public func loadBackfillCheckpoint() throws -> PhotosBackfillCheckpoint? {
    try queue.sync {
      let stmt = try db.prepare(
        """
        SELECT cursor_offset, started_at, updated_at, cleanly_interrupted, consecutive_unclean_starts, processed_count
        FROM backfill_checkpoint WHERE id = 1
        """
      )
      for row in stmt {
        guard let cursor = row[0] as? Int64,
          let started = row[1] as? Double,
          let updated = row[2] as? Double,
          let clean = row[3] as? Int64,
          let crashes = row[4] as? Int64,
          let processed = row[5] as? Int64
        else { continue }
        return PhotosBackfillCheckpoint(
          cursorOffset: Int(cursor),
          startedAt: Date(timeIntervalSince1970: started),
          updatedAt: Date(timeIntervalSince1970: updated),
          cleanlyInterrupted: clean != 0,
          consecutiveUncleanStarts: Int(crashes),
          processedCount: Int(processed)
        )
      }
      return nil
    }
  }

  public func markBackfillInterruptedCleanly() throws {
    _ = try queue.sync {
      try db.run(
        """
        UPDATE backfill_checkpoint SET cleanly_interrupted = 1, consecutive_unclean_starts = 0,
          updated_at = ? WHERE id = 1
        """, Date().timeIntervalSince1970)
    }
  }

  public func clearBackfillCheckpoint() throws {
    _ = try queue.sync {
      try db.run("DELETE FROM backfill_checkpoint WHERE id = 1")
    }
  }

  public func recordReconciliationRun(
    runID: String,
    ranAt: Date,
    counts: PhotosInventoryCounts,
    reportJSON: String
  ) throws {
    _ = try queue.sync {
      try db.run(
        """
        INSERT INTO reconciliation_runs(
          run_id, ran_at, total_baseline, verified_count, pending_count,
          excluded_count, conflict_count, source_deleted_retained_count, report_json
        ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
        runID,
        ranAt.timeIntervalSince1970,
        counts.totalBaseline,
        counts.verifiedCount,
        counts.pendingCount,
        counts.excludedCount,
        counts.conflictCount,
        counts.sourceDeletedRetainedCount,
        reportJSON
      )
    }
  }

  private func fetchAssetRow(assetID: String) throws -> PhotosAssetRecord? {
    let stmt = try db.prepare(
      """
      SELECT asset_id, relative_asset_dir, creation_date, media_type, status,
             pending_reason, exclusion_reason, conflict_reason, missing_components_json,
             current_revision_name, current_revision_number, current_fingerprint,
             discovered_at, last_seen_at, last_verified_at
      FROM assets WHERE asset_id = ? LIMIT 1
      """,
      assetID
    )
    for row in stmt {
      return parseAssetRow(row)
    }
    return nil
  }

  private func parseAssetRow(_ row: Statement.Element) -> PhotosAssetRecord? {
    guard let assetID = row[0] as? String,
      let relativeDir = row[1] as? String,
      let creationEpoch = row[2] as? Double,
      let mediaType = row[3] as? String,
      let statusRaw = row[4] as? String,
      let status = PhotosAssetStatus(rawValue: statusRaw),
      let revNum64 = row[10] as? Int64,
      let discoveredEpoch = row[12] as? Double,
      let lastSeenEpoch = row[13] as? Double
    else {
      return nil
    }
    let pendingReason = (row[5] as? String).flatMap(PendingReason.init(rawValue:))
    let missingJSON = (row[8] as? String) ?? "[]"
    let missing = (try? JSONDecoder().decode([String].self, from: Data(missingJSON.utf8))) ?? []

    return PhotosAssetRecord(
      assetID: assetID,
      relativeAssetDir: relativeDir,
      creationDate: Date(timeIntervalSince1970: creationEpoch),
      mediaType: mediaType,
      status: status,
      pendingReason: pendingReason,
      exclusionReason: row[6] as? String,
      conflictReason: row[7] as? String,
      missingComponents: missing,
      currentRevisionName: row[9] as? String,
      currentRevisionNumber: Int(revNum64),
      currentFingerprint: row[11] as? String,
      discoveredAt: Date(timeIntervalSince1970: discoveredEpoch),
      lastSeenAt: Date(timeIntervalSince1970: lastSeenEpoch),
      lastVerifiedAt: (row[14] as? Double).map { Date(timeIntervalSince1970: $0) }
    )
  }
}
