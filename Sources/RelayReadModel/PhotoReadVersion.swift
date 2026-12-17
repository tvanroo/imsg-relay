import Foundation
import PhotosRelayCore

struct PhotoReadVersion: Sendable, Equatable {
  let created: Date
  let modified: Date
  let latitude: Double?
  let longitude: Double?
  let altitude: Double?
  let resources: [PhotosResourceDescriptor]

  init(_ asset: PhotosAssetDescriptor) {
    created = asset.creationDate
    modified = asset.modificationDate
    latitude = asset.latitude
    longitude = asset.longitude
    altitude = asset.altitude
    resources = asset.resources
  }
}

#if os(macOS)
  import ImageIO

  extension PhotoReadVersion {
    // Original image metadata may predate edits made in Photos.
    var currentMetadata: [CFString: Any] {
      let formatter = DateFormatter()
      formatter.locale = Locale(identifier: "en_US_POSIX")
      formatter.timeZone = TimeZone(secondsFromGMT: 0)
      formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
      var properties: [CFString: Any] = [
        kCGImagePropertyExifDictionary: [
          kCGImagePropertyExifDateTimeOriginal: formatter.string(from: created),
          kCGImagePropertyExifOffsetTimeOriginal: "+00:00",
        ]
      ]
      if let latitude, let longitude, abs(latitude) <= 90, abs(longitude) <= 180 {
        var gps: [CFString: Any] = [
          kCGImagePropertyGPSLatitude: abs(latitude),
          kCGImagePropertyGPSLatitudeRef: latitude < 0 ? "S" : "N",
          kCGImagePropertyGPSLongitude: abs(longitude),
          kCGImagePropertyGPSLongitudeRef: longitude < 0 ? "W" : "E",
        ]
        if let altitude, altitude.isFinite {
          gps[kCGImagePropertyGPSAltitude] = abs(altitude)
          gps[kCGImagePropertyGPSAltitudeRef] = altitude < 0 ? 1 : 0
        }
        properties[kCGImagePropertyGPSDictionary] = gps
      }
      return properties
    }
  }
#endif
