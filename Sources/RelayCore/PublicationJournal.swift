import Foundation
import SQLite

public enum JournalIntentState: String, Codable, Sendable, Equatable {
  case stagingComplete = "staging_complete"
  case uploading
  case publishing
  case verified
  case conflict
  case failed
  case abandoned
}

public struct PublicationIntentRecord: Codable, Sendable, Equatable {
  public let intentID: String
  public let pipelineID: String
  public let assetID: String
  public let relativeAssetDir: String
  public let revisionName: String
  public let revisionNumber: Int
  public let fingerprint: String
  public let destinationID: String
  public let tempRelativePath: String
  public let finalRelativePath: String
  public let state: JournalIntentState
  public let createdAt: Date
  public let updatedAt: Date
  public let errorMessage: String?

  public init(
    intentID: String,
    pipelineID: String,
    assetID: String,
    relativeAssetDir: String,
    revisionName: String,
    revisionNumber: Int,
    fingerprint: String,
    destinationID: String,
    tempRelativePath: String,
    finalRelativePath: String,
    state: JournalIntentState,
    createdAt: Date = Date(),
    updatedAt: Date = Date(),
    errorMessage: String? = nil
  ) {
    self.intentID = intentID
    self.pipelineID = pipelineID
    self.assetID = assetID
    self.relativeAssetDir = relativeAssetDir
    self.revisionName = revisionName
    self.revisionNumber = revisionNumber
    self.fingerprint = fingerprint
    self.destinationID = destinationID
    self.tempRelativePath = tempRelativePath
    self.finalRelativePath = finalRelativePath
    self.state = state
    self.createdAt = createdAt
    self.updatedAt = updatedAt
    self.errorMessage = errorMessage
  }
}

public final class PublicationJournal: @unchecked Sendable {
  private let db: Connection
  private let queue = DispatchQueue(label: "com.mac-relay.publication-journal")

  public init(path: String = RelayCorePaths.journalDatabase.path) throws {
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

        CREATE TABLE IF NOT EXISTS publication_intents (
          intent_id TEXT PRIMARY KEY,
          pipeline_id TEXT NOT NULL,
          asset_id TEXT NOT NULL,
          relative_asset_dir TEXT NOT NULL,
          revision_name TEXT NOT NULL,
          revision_number INTEGER NOT NULL,
          fingerprint TEXT NOT NULL,
          destination_id TEXT NOT NULL,
          temp_relative_path TEXT NOT NULL,
          final_relative_path TEXT NOT NULL,
          state TEXT NOT NULL,
          created_at REAL NOT NULL,
          updated_at REAL NOT NULL,
          error_message TEXT
        );

        CREATE INDEX IF NOT EXISTS idx_intents_pipeline_state
          ON publication_intents(pipeline_id, state);
        CREATE INDEX IF NOT EXISTS idx_intents_asset
          ON publication_intents(asset_id, created_at);
        """)
    }
  }

  public func recordIntent(_ intent: PublicationIntentRecord) throws {
    _ = try queue.sync {
      try db.run(
        """
        INSERT OR REPLACE INTO publication_intents(
          intent_id, pipeline_id, asset_id, relative_asset_dir, revision_name, revision_number,
          fingerprint, destination_id, temp_relative_path, final_relative_path, state,
          created_at, updated_at, error_message
        ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
        intent.intentID,
        intent.pipelineID,
        intent.assetID,
        intent.relativeAssetDir,
        intent.revisionName,
        intent.revisionNumber,
        intent.fingerprint,
        intent.destinationID,
        intent.tempRelativePath,
        intent.finalRelativePath,
        intent.state.rawValue,
        intent.createdAt.timeIntervalSince1970,
        intent.updatedAt.timeIntervalSince1970,
        intent.errorMessage
      )
    }
  }

  public func updateState(
    intentID: String,
    state: JournalIntentState,
    errorMessage: String? = nil
  ) throws {
    _ = try queue.sync {
      try db.run(
        """
        UPDATE publication_intents
        SET state = ?, updated_at = ?, error_message = ?
        WHERE intent_id = ?
        """,
        state.rawValue,
        Date().timeIntervalSince1970,
        errorMessage,
        intentID
      )
    }
  }

  public func intent(id intentID: String) throws -> PublicationIntentRecord? {
    try queue.sync {
      let stmt = try db.prepare(
        """
        SELECT intent_id, pipeline_id, asset_id, relative_asset_dir, revision_name, revision_number,
               fingerprint, destination_id, temp_relative_path, final_relative_path, state,
               created_at, updated_at, error_message
        FROM publication_intents
        WHERE intent_id = ?
        LIMIT 1
        """,
        intentID
      )
      for row in stmt {
        return Self.parseRow(row)
      }
      return nil
    }
  }

  public func incompleteIntents(pipelineID: String) throws -> [PublicationIntentRecord] {
    try queue.sync {
      let stmt = try db.prepare(
        """
        SELECT intent_id, pipeline_id, asset_id, relative_asset_dir, revision_name, revision_number,
               fingerprint, destination_id, temp_relative_path, final_relative_path, state,
               created_at, updated_at, error_message
        FROM publication_intents
        WHERE pipeline_id = ?
          AND state IN ('staging_complete', 'uploading', 'publishing')
        ORDER BY created_at ASC
        """,
        pipelineID
      )
      var rows: [PublicationIntentRecord] = []
      for row in stmt {
        if let rec = Self.parseRow(row) {
          rows.append(rec)
        }
      }
      return rows
    }
  }

  public func allIntents(pipelineID: String) throws -> [PublicationIntentRecord] {
    try queue.sync {
      let stmt = try db.prepare(
        """
        SELECT intent_id, pipeline_id, asset_id, relative_asset_dir, revision_name, revision_number,
               fingerprint, destination_id, temp_relative_path, final_relative_path, state,
               created_at, updated_at, error_message
        FROM publication_intents
        WHERE pipeline_id = ?
        ORDER BY created_at ASC
        """,
        pipelineID
      )
      var rows: [PublicationIntentRecord] = []
      for row in stmt {
        if let rec = Self.parseRow(row) {
          rows.append(rec)
        }
      }
      return rows
    }
  }

  private static func parseRow(_ row: Statement.Element) -> PublicationIntentRecord? {
    guard
      let intentID = row[0] as? String,
      let pipelineID = row[1] as? String,
      let assetID = row[2] as? String,
      let relativeAssetDir = row[3] as? String,
      let revisionName = row[4] as? String,
      let revNum64 = row[5] as? Int64,
      let fingerprint = row[6] as? String,
      let destinationID = row[7] as? String,
      let tempRelativePath = row[8] as? String,
      let finalRelativePath = row[9] as? String,
      let stateRaw = row[10] as? String,
      let state = JournalIntentState(rawValue: stateRaw),
      let createdEpoch = row[11] as? Double,
      let updatedEpoch = row[12] as? Double
    else {
      return nil
    }
    return PublicationIntentRecord(
      intentID: intentID,
      pipelineID: pipelineID,
      assetID: assetID,
      relativeAssetDir: relativeAssetDir,
      revisionName: revisionName,
      revisionNumber: Int(revNum64),
      fingerprint: fingerprint,
      destinationID: destinationID,
      tempRelativePath: tempRelativePath,
      finalRelativePath: finalRelativePath,
      state: state,
      createdAt: Date(timeIntervalSince1970: createdEpoch),
      updatedAt: Date(timeIntervalSince1970: updatedEpoch),
      errorMessage: row[13] as? String
    )
  }
}
