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

  /// A verified revision at one destination says nothing about the other copies.
  public convenience init(
    destinationID: String, directory: URL = RelayCorePaths.appSupportDirectory
  ) throws {
    let key = DigestUtils.sha256Hex(string: destinationID)
    try self.init(path: directory.appendingPathComponent("sources-" + key + ".sqlite").path)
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

extension SourcesInventoryStore {
  private static func legacyFileExists(at url: URL) throws -> Bool {
    do {
      let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
      guard attributes[.type] as? FileAttributeType == .typeRegular else {
        throw CocoaError(.fileReadUnsupportedScheme)
      }
      return true
    } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
      return false
    }
  }

  /// Pin the original primary for each source before the first storage edit.
  /// No matching primary is a durable decision too. Never infer an owner from a
  /// later backup, an added destination, or the order of the storage list.
  public static func prepareLegacyMigration(
    config: MultiRelayConfig, directory: URL = RelayCorePaths.appSupportDirectory
  ) throws {
    let legacy = directory.appendingPathComponent("sources-state.sqlite")
    guard try legacyFileExists(at: legacy) else { return }
    let registry = try Connection(directory.appendingPathComponent("sources-migration.sqlite").path)
    registry.busyTimeout = 2
    try registry.transaction(.immediate) {
      try registry.execute(
        """
        CREATE TABLE IF NOT EXISTS original_primary (
          kind TEXT PRIMARY KEY, destination_id TEXT
        )
        """)
      let sources: [(ArchiveSource, PipelineKind)] = [
        (.voiceMemos, .voiceMemos), (.notes, .appleNotes), (.contacts, .contactsSnapshot),
      ]
      for (source, kind) in sources {
        let owner = config.primaryID(for: source).flatMap { id -> String? in
          let matches = config.destinations.filter { $0.id == id }
          guard !id.isEmpty, matches.count == 1, source.accepts(matches[0].kind) else { return nil }
          return id
        }
        try registry.run(
          "INSERT OR IGNORE INTO original_primary(kind,destination_id) VALUES(?,?)",
          kind.rawValue, owner)
      }
    }
  }

  /// Each target commits its import and receipt together. A crash may leave
  /// other targets outstanding, but never overwrites a newer scoped row or
  /// copies more records from the shared store after a successful migration.
  public static func migrateLegacyIfNeeded(
    config: MultiRelayConfig, directory: URL = RelayCorePaths.appSupportDirectory,
    destinationID: String? = nil
  ) throws {
    let legacy = directory.appendingPathComponent("sources-state.sqlite")
    guard try legacyFileExists(at: legacy) else { return }
    try prepareLegacyMigration(config: config, directory: directory)
    let registry = try Connection(
      directory.appendingPathComponent("sources-migration.sqlite").path, readonly: true)
    registry.busyTimeout = 2
    let query = try registry.prepare(
      "SELECT kind,destination_id FROM original_primary WHERE destination_id IS NOT NULL")
    var owners: [String: [String]] = [:]
    while let row = try query.failableNext() {
      guard let kind = row[0] as? String, let id = row[1] as? String,
        destinationID == nil || id == destinationID
      else { continue }
      owners[id, default: []].append(kind)
    }
    var firstError: Error?
    for (id, kinds) in owners {
      do {
        let target = try SourcesInventoryStore(destinationID: id, directory: directory)
        try target.importLegacy(legacy, kinds: kinds)
      } catch {
        if firstError == nil { firstError = error }
      }
    }
    if let firstError { throw firstError }
  }

  private func importLegacy(_ legacy: URL, kinds: [String]) throws {
    try queue.sync {
      try db.execute("CREATE TABLE IF NOT EXISTS migration_receipts (name TEXT PRIMARY KEY)")
      if try db.scalar("SELECT 1 FROM migration_receipts WHERE name = 'legacy-v1'") != nil {
        return
      }
      try db.run("ATTACH DATABASE ? AS previous", legacy.absoluteString + "?mode=ro")
      defer { try? db.execute("DETACH DATABASE previous") }
      try db.transaction(.immediate) {
        if try db.scalar("SELECT 1 FROM migration_receipts WHERE name = 'legacy-v1'") != nil {
          return
        }
        for kind in kinds {
          try db.run(
            """
            INSERT INTO main.source_items (
              item_key,source_kind,relative_dir,current_revision_name,current_revision_number,
              current_fingerprint,status,updated_at
            )
            SELECT item_key,source_kind,relative_dir,current_revision_name,current_revision_number,
                   current_fingerprint,status,updated_at
            FROM previous.source_items WHERE source_kind = ?
            ON CONFLICT(item_key) DO NOTHING
            """, kind)
        }
        try db.run("INSERT INTO migration_receipts(name) VALUES ('legacy-v1')")
      }
    }
  }
}
