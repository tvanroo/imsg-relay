import Foundation
import RelayCore
import SQLite

public enum AdditionalSourceItemStatus: String, Codable, Sendable, Equatable {
  case verified
  case conflict
  case sourceDeletedRetained = "source_deleted_retained"
}

public struct AdditionalSourceItemRecord: Codable, Sendable, Equatable {
  public let itemKey: String
  public let sourceKind: String
  public let relativeDir: String
  public let currentRevisionName: String
  public let currentRevisionNumber: Int
  public let currentFingerprint: String
  public let status: AdditionalSourceItemStatus
  public let updatedAt: Date
}

public final class SourcesInventoryStore: @unchecked Sendable {
  private let db: Connection
  private let queue = DispatchQueue(label: "com.mac-relay.additional-sources")

  public init(path: String = RelayCorePaths.additionalSourcesDatabase.path) throws {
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

        CREATE TABLE IF NOT EXISTS source_items (
          item_key TEXT PRIMARY KEY,
          source_kind TEXT NOT NULL,
          relative_dir TEXT NOT NULL,
          current_revision_name TEXT NOT NULL,
          current_revision_number INTEGER NOT NULL,
          current_fingerprint TEXT NOT NULL,
          status TEXT NOT NULL,
          updated_at REAL NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_source_items_kind
          ON source_items(source_kind, status);
        """)
    }
  }

  public func recordVerified(
    itemKey: String,
    sourceKind: PipelineKind,
    relativeDir: String,
    revisionName: String,
    revisionNumber: Int,
    fingerprint: String,
    updatedAt: Date = Date()
  ) throws {
    _ = try queue.sync {
      try db.run(
        """
        INSERT OR REPLACE INTO source_items(
          item_key, source_kind, relative_dir, current_revision_name,
          current_revision_number, current_fingerprint, status, updated_at
        ) VALUES(?, ?, ?, ?, ?, ?, ?, ?)
        """,
        itemKey,
        sourceKind.rawValue,
        relativeDir,
        revisionName,
        revisionNumber,
        fingerprint,
        AdditionalSourceItemStatus.verified.rawValue,
        updatedAt.timeIntervalSince1970
      )
    }
  }

  public func recordConflict(
    itemKey: String,
    sourceKind: PipelineKind,
    relativeDir: String,
    revisionName: String,
    revisionNumber: Int,
    fingerprint: String
  ) throws {
    _ = try queue.sync {
      try db.run(
        """
        INSERT OR REPLACE INTO source_items(
          item_key, source_kind, relative_dir, current_revision_name,
          current_revision_number, current_fingerprint, status, updated_at
        ) VALUES(?, ?, ?, ?, ?, ?, ?, ?)
        """,
        itemKey,
        sourceKind.rawValue,
        relativeDir,
        revisionName,
        revisionNumber,
        fingerprint,
        AdditionalSourceItemStatus.conflict.rawValue,
        Date().timeIntervalSince1970
      )
    }
  }

  public func markMissingRetained(sourceKind: PipelineKind, seenKeys: Set<String>) throws -> Int {
    try queue.sync {
      let stmt = try db.prepare(
        "SELECT item_key FROM source_items WHERE source_kind = ? AND status = 'verified'",
        sourceKind.rawValue
      )
      var missing: [String] = []
      for row in stmt {
        if let key = row[0] as? String, !seenKeys.contains(key) {
          missing.append(key)
        }
      }
      for key in missing {
        _ = try db.run(
          "UPDATE source_items SET status = ?, updated_at = ? WHERE item_key = ?",
          AdditionalSourceItemStatus.sourceDeletedRetained.rawValue,
          Date().timeIntervalSince1970,
          key
        )
      }
      return missing.count
    }
  }

  public func item(key: String) throws -> AdditionalSourceItemRecord? {
    try queue.sync {
      let stmt = try db.prepare(
        """
        SELECT item_key, source_kind, relative_dir, current_revision_name,
               current_revision_number, current_fingerprint, status, updated_at
        FROM source_items WHERE item_key = ? LIMIT 1
        """,
        key
      )
      for row in stmt {
        return parse(row)
      }
      return nil
    }
  }

  public func items(sourceKind: PipelineKind) throws -> [AdditionalSourceItemRecord] {
    try queue.sync {
      let stmt = try db.prepare(
        """
        SELECT item_key, source_kind, relative_dir, current_revision_name,
               current_revision_number, current_fingerprint, status, updated_at
        FROM source_items WHERE source_kind = ?
        ORDER BY updated_at DESC
        """,
        sourceKind.rawValue
      )
      var results: [AdditionalSourceItemRecord] = []
      for row in stmt {
        if let rec = parse(row) {
          results.append(rec)
        }
      }
      return results
    }
  }

  private func parse(_ row: Statement.Element) -> AdditionalSourceItemRecord? {
    guard let key = row[0] as? String,
      let kind = row[1] as? String,
      let relDir = row[2] as? String,
      let revName = row[3] as? String,
      let revNum64 = row[4] as? Int64,
      let fp = row[5] as? String,
      let statusRaw = row[6] as? String,
      let status = AdditionalSourceItemStatus(rawValue: statusRaw),
      let updated = row[7] as? Double
    else { return nil }
    return AdditionalSourceItemRecord(
      itemKey: key,
      sourceKind: kind,
      relativeDir: relDir,
      currentRevisionName: revName,
      currentRevisionNumber: Int(revNum64),
      currentFingerprint: fp,
      status: status,
      updatedAt: Date(timeIntervalSince1970: updated)
    )
  }
}
