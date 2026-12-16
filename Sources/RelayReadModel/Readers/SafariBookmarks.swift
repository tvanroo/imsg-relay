import Foundation

/// A bounded, in-memory, category-specific index. The local resource picker
/// primes it. Rebuild on a worker when a plist changes, never serve stale hits.
actor SafariBookmarkIndex {
  private var indexes: [String: (stamp: String, entries: [SafariItem])] = [:]

  func entries(_ store: SafariStore, deadline: ContinuousClock.Instant) async throws -> [SafariItem]
  {
    try Task.checkCancellation()
    guard ReaderPrivacy.status([store.url]) == .authorized else {
      indexes[store.id] = nil
      throw ReaderError.denied
    }
    let stamp = try ReaderPrivacy.snapshot([store.url])
    if let previous = indexes[store.id], previous.stamp == stamp { return previous.entries }
    indexes[store.id] = nil
    let worker = Task.detached(priority: .utility) {
      try Self.parse(store, deadline: deadline)
    }
    let entries = try await withTaskCancellationHandler {
      try await worker.value
    } onCancel: {
      worker.cancel()
    }
    try Task.checkCancellation()
    guard try ReaderPrivacy.snapshot([store.url]) == stamp else { throw ReaderError.busy }
    if indexes.count >= 4 { indexes.removeAll() }
    indexes[store.id] = (stamp, entries)
    return entries
  }

  private static func parse(_ store: SafariStore, deadline: ContinuousClock.Instant) throws
    -> [SafariItem]
  {
    let data = try ReaderPrivacy.data(store.url, maxBytes: 8 * 1024 * 1024)
    guard
      let root = try? PropertyListSerialization.propertyList(from: data, format: nil)
        as? [String: Any],
      root["WebBookmarkFileVersion"] as? Int == 1,
      root["WebBookmarkType"] as? String == "WebBookmarkTypeList"
    else { throw ReaderError.unsupported }
    var result: [SafariItem] = []
    var remaining = 20_000
    func walk(_ node: [String: Any], depth: Int, reading: Bool) throws {
      try Task.checkCancellation()
      guard ContinuousClock.now < deadline else { throw ReaderError.busy }
      guard remaining > 0, depth <= 32 else { throw ReaderError.tooLarge }
      remaining -= 1
      // Refuse privacy markers of unknown meaning even on an enclosing list.
      for key in node.keys {
        let lower = key.lowercased()
        if ["privat", "delet", "encrypt", "lock", "trash", "hidden", "expir"].contains(where: {
          lower.contains($0)
        }) {
          return
        }
      }
      switch node["WebBookmarkType"] as? String {
      case "WebBookmarkTypeList":
        let list = reading || node["Title"] as? String == "com.apple.ReadingList"
        if list && store.kind != .readingList { return }
        guard let children = node["Children"] as? [[String: Any]] else { return }
        for child in children { try walk(child, depth: depth + 1, reading: list) }
      case "WebBookmarkTypeLeaf":
        guard reading == (store.kind == .readingList),
          reading == (node["ReadingList"] != nil),
          !reading || node["ReadingList"] is [String: Any],
          let url = node["URLString"] as? String, url.utf8.count <= 8192
        else { return }
        let info = node["URIDictionary"] as? [String: Any]
        let title = info?["title"] as? String ?? ""
        guard title.utf8.count <= 4096 else { return }
        let date = (node["ReadingList"] as? [String: Any])?["DateAdded"] as? Date
        if let date,
          !date.timeIntervalSinceReferenceDate.isFinite
            || abs(date.timeIntervalSinceReferenceDate) > 4e9
        {
          return
        }
        result.append(
          SafariItem(
            row: Int64(result.count + 1), date: date,
            identity: node["WebBookmarkUUID"] as? String ?? "", title: title, url: url))
      default:
        return
      }
    }
    try walk(root, depth: 0, reading: false)
    return result
  }
}
