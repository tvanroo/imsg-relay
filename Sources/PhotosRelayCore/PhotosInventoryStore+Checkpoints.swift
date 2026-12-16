import Foundation
import RelayCore
import SQLite

extension PhotosInventoryStore {
  public func saveBackfillCheckpoint(_ cp: PhotosBackfillCheckpoint) throws {
    _ = try withDatabase { db in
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
    try withDatabase { db in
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
    _ = try withDatabase { db in
      try db.run(
        """
        UPDATE backfill_checkpoint SET cleanly_interrupted = 1, consecutive_unclean_starts = 0,
          updated_at = ? WHERE id = 1
        """, Date().timeIntervalSince1970)
    }
  }

  public func clearBackfillCheckpoint() throws {
    _ = try withDatabase { db in
      try db.run("DELETE FROM backfill_checkpoint WHERE id = 1")
    }
  }

  public func recordReconciliationRun(
    runID: String,
    ranAt: Date,
    counts: PhotosInventoryCounts,
    reportJSON: String
  ) throws {
    _ = try withDatabase { db in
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
}
