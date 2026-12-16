import Foundation
import RelayCore
import SQLite

extension PhotosInventoryStore {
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

    try withDatabase { db in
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
    _ = try withDatabase { db in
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
    try withDatabase { db in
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
    try withDatabase { db in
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
    _ = try withDatabase { db in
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
    _ = try withDatabase { db in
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
    _ = try withDatabase { db in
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
}
