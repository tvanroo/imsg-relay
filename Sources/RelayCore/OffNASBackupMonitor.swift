import Foundation

public struct OffNASBackupMonitor: Sendable {
  public init() {}

  public func evaluate(
    archiveRootURL: URL,
    markerRelativePath: String = ".mac-relay-backup-status.json",
    maxStaleHours: Int = 48,
    now: Date = Date()
  ) -> OffNASBackupStatus {
    let markerURL = archiveRootURL.appendingPathComponent(markerRelativePath)
    guard FileManager.default.fileExists(atPath: markerURL.path) else {
      return OffNASBackupStatus(
        state: .missing,
        detail: "No off-NAS backup status marker found at \(markerURL.path)."
      )
    }

    do {
      let data = try Data(contentsOf: markerURL)
      let decoder = JSONDecoder()
      decoder.dateDecodingStrategy = .custom { decoder in
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        let frac = ISO8601DateFormatter()
        frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = frac.date(from: raw) { return d }
        let std = ISO8601DateFormatter()
        std.formatOptions = [.withInternetDateTime]
        if let d = std.date(from: raw) { return d }
        throw DecodingError.dataCorruptedError(
          in: container, debugDescription: "Invalid ISO-8601 date: \(raw)")
      }
      let marker = try decoder.decode(OffNASBackupMarker.self, from: data)
      let ageHours = max(0, now.timeIntervalSince(marker.completedAt) / 3600.0)

      if !marker.verified {
        return OffNASBackupStatus(
          state: .unverified,
          lastCompletedAt: marker.completedAt,
          tool: marker.tool,
          snapshotID: marker.snapshotID,
          target: marker.target,
          ageHours: ageHours,
          detail: "Off-NAS backup (\(marker.tool) -> \(marker.target)) reported verified=false."
        )
      }

      if ageHours > Double(max(1, maxStaleHours)) {
        return OffNASBackupStatus(
          state: .stale,
          lastCompletedAt: marker.completedAt,
          tool: marker.tool,
          snapshotID: marker.snapshotID,
          target: marker.target,
          ageHours: ageHours,
          detail:
            String(
              format: "Off-NAS backup is stale (%.1fh old > %dh max).",
              ageHours, maxStaleHours
            )
        )
      }

      return OffNASBackupStatus(
        state: .ok,
        lastCompletedAt: marker.completedAt,
        tool: marker.tool,
        snapshotID: marker.snapshotID,
        target: marker.target,
        ageHours: ageHours,
        detail: "\(marker.tool) snapshot \(marker.snapshotID) -> \(marker.target)"
      )
    } catch {
      return OffNASBackupStatus(
        state: .parseError,
        detail: "Failed to parse off-NAS backup marker: \(error.localizedDescription)"
      )
    }
  }
}
