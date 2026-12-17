import CoreFoundation
import Foundation

/// Apply the same response checks to search results, direct reads and preview authorization.
/// Search filters alone cannot establish eligibility for an individual asset.
enum ImmichAssetPrivacy {
  static func validID(_ id: String) -> Bool {
    guard id.utf8.count == 36, let uuid = UUID(uuidString: id) else { return false }
    return uuid.uuidString.lowercased() == id.lowercased()
  }

  static func eligible(_ dict: [String: Any]) -> Bool {
    guard let id = dict["id"] as? String, validID(id),
      let type = dict["type"] as? String, type == "IMAGE" || type == "VIDEO",
      boolean(dict["isTrashed"]) == false
    else { return false }

    // Immich's AssetResponseDto reports deletion independently of visibility.
    // Pre-visibility versions (e.g. v1.120) reported only the archive flag.
    if let visibility = dict["visibility"] {
      guard visibility as? String == "timeline" else { return false }
    } else {
      guard boolean(dict["isArchived"]) == false else { return false }
    }

    for key in ["isArchived", "isHidden", "isLocked", "isOffline", "isDeleted"] {
      if let flag = dict[key], boolean(flag) != false { return false }
    }
    for key in ["isVisible", "hasMetadata"] {
      if let flag = dict[key], boolean(flag) != true { return false }
    }
    for field in ["deletedAt", "trashedAt"] {
      if let date = dict[field], !(date is NSNull) { return false }
    }
    if let status = dict["status"], status as? String != "active" { return false }
    return true
  }

  static func personName(_ person: [String: Any]) -> String? {
    guard person["isHidden"] == nil || boolean(person["isHidden"]) == false,
      let name = text(person["name"] as? String), name.utf8.count <= 256
    else { return nil }
    return name
  }

  private static func boolean(_ value: Any?) -> Bool? {
    // JSONSerialization bridges both numbers and booleans to NSNumber.
    // A numeric zero must not count as an explicit false.
    guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID()
    else { return nil }
    return number.boolValue
  }

  // Reject a path-bearing metadata field in full. Returning just the leaf name
  // or a truncated prefix can still reveal sensitive directory or file names.
  private static let path = try? NSRegularExpression(
    pattern:
      #"(?<!\s)/|/(?!\s)|[\\∕⁄]|\bfile:|%(?:25)*(?:2f|5c)|&(?:sol|bsol|#0*(?:47|92)|#x0*(?:2f|5c));"#,
    options: .caseInsensitive)

  static func text(_ value: String?) -> String? {
    guard let value, value.utf8.count <= 4096, let path else { return nil }
    let cleaned = ReaderPrivacy.clean(value)
    guard !cleaned.isEmpty, cleaned.utf8.count <= 4096 else { return nil }
    var candidate = cleaned
    for depth in 0...2 {
      let range = NSRange(candidate.startIndex..<candidate.endIndex, in: candidate)
      guard path.firstMatch(in: candidate, range: range) == nil else { return nil }
      guard candidate.contains("%"), let decoded = candidate.removingPercentEncoding,
        decoded != candidate
      else { break }
      guard depth < 2 else { return nil }
      candidate = decoded.precomposedStringWithCompatibilityMapping
    }
    return cleaned
  }
}
