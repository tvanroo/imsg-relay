import Foundation

/// Compare each field to the last accepted value. Missing values are never
/// treated as deletions. A winner still requires permission in that direction.
public struct LibraryEdits: Equatable, Sendable {
  public let favorite: PreferredLibrary?
  public let date: PreferredLibrary?
  public let location: PreferredLibrary?
  public let remoteDate: Date?

  private struct Point {
    let latitude: Double
    let longitude: Double

    init?(_ latitude: Double?, _ longitude: Double?) {
      guard let latitude, let longitude else { return nil }
      self.latitude = latitude
      self.longitude = longitude
    }

    func matches(_ other: Point) -> Bool {
      abs(latitude - other.latitude) <= 0.0001 && abs(longitude - other.longitude) <= 0.0001
    }
  }

  public init(
    baseline: ArchiveManifest?, localFavorite: Bool, localDate: Date, latitude: Double?,
    longitude: Double?, remote: ImmichRemoteAsset, preferred: PreferredLibrary
  ) {
    func winner<T>(
      _ baseline: T?, _ local: T?, _ remote: T?, equal: (T, T) -> Bool
    ) -> PreferredLibrary? {
      guard let local else { return remote == nil ? nil : .immich }
      guard let remote else { return .applePhotos }
      if equal(local, remote) { return nil }
      if let baseline {
        if equal(local, baseline) { return .immich }
        if equal(remote, baseline) { return .applePhotos }
      }
      return preferred
    }

    let date =
      Self.parseDate(remote.exifInfo?.dateTimeOriginal) ?? Self.parseDate(remote.fileCreatedAt)
    remoteDate = date
    favorite = winner(baseline?.isFavorite, localFavorite, remote.isFavorite, equal: ==)
    self.date = winner(baseline?.effectiveCreationDate, localDate, date) {
      abs($0.timeIntervalSince($1)) <= 2
    }
    location = winner(
      Point(baseline?.latitude, baseline?.longitude), Point(latitude, longitude),
      Point(remote.exifInfo?.latitude, remote.exifInfo?.longitude)
    ) { $0.matches($1) }
  }

  private static func parseDate(_ raw: String?) -> Date? {
    guard let raw else { return nil }
    return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw))
      ?? (try? Date.ISO8601FormatStyle().parse(raw))
  }
}
