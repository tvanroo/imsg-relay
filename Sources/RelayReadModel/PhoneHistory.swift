import Foundation

public enum PhoneCategory: String, CaseIterable, Sendable {
  case messages = "Messages"
  case pictures = "Pictures"
  case location = "GPS history"
  case activity = "Activity"
  public var sources: [String] {
    switch self {
    case .messages: ["android_sms", "android_shared_text"]
    case .pictures: ["android_photos"]
    case .location: ["android_location"]
    case .activity: ["android_activity"]
    }
  }
}

public struct PhoneRecord: Sendable, Identifiable {
  public let id: String
  public let source: String
  public let date: Date
  public let text: String
  public let picture: URL?
}

extension PhoneRegistry {
  private struct Entry: Decodable {
    let device: String
    let time: Int64
    let text: String
  }

  public func history(
    _ phone: PhoneGrant, category: PhoneCategory, now: Date = Date(),
    purge: Bool = false, allowed: Set<String>? = nil
  ) throws -> [PhoneRecord] {
    var rows = [PhoneRecord]()
    let fm = FileManager.default
    let days = phone.retentionDays?[category.rawValue] ?? 0
    let cutoff = days > 0 ? now.addingTimeInterval(-86400 * Double(days)) : Date.distantPast
    for source in category.sources where allowed?.contains(source) != false {
      let dir = root.appendingPathComponent(source)
      guard fm.fileExists(atPath: dir.path) else { continue }
      guard try dir.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
        continue
      }
      for url in try fm.contentsOfDirectory(
        at: dir, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
      where url.pathExtension == "json" {
        try Task.checkCancellation()
        let id = url.deletingPathExtension().lastPathComponent
        guard id.utf8.count == 43,
          id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }),
          let info = try? url.resourceValues(forKeys: [
            .isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey,
          ]),
          info.isRegularFile == true, info.isSymbolicLink != true,
          (info.fileSize ?? Int.max) <= 256_000,
          let data = try? Data(contentsOf: url),
          let entry = try? JSONDecoder().decode(Entry.self, from: data), entry.device == phone.id
        else { continue }
        let date = Date(timeIntervalSince1970: Double(entry.time) / 1000)
        var picture: URL?
        if category == .pictures {
          let jpg = dir.appendingPathComponent(id + ".jpg")
          if let info = try? jpg.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
            info.isRegularFile == true, info.isSymbolicLink != true
          {
            picture = jpg
          }
        }
        if date < cutoff {
          if purge {
            guard let current = try load().first(where: { $0.id == phone.id }),
              current.retentionDays == phone.retentionDays
            else { return [] }
            if let picture { try fm.removeItem(at: picture) }
            try fm.removeItem(at: url)
          }
          continue
        }
        rows.append(.init(id: id, source: source, date: date, text: entry.text, picture: picture))
      }
    }
    return rows.sorted { ($0.date, $0.id) > ($1.date, $1.id) }
  }
}
