import Foundation

/// A bounded, in-memory, category-specific index. The local resource picker
/// primes it. Rebuild on a worker when a plist changes, never serve stale hits.
actor SafariBookmarkIndex {
  private struct Build {
    let stamp: String
    let generation: UUID
    let task: Task<[SafariItem], Error>
  }

  private var indexes: [String: (stamp: String, entries: [SafariItem])] = [:]
  private var pending: [String: Build] = [:]

  func retainOnly(_ approved: Set<String>) {
    indexes = indexes.filter { approved.contains($0.key) }
    for id in pending.keys where !approved.contains(id) {
      pending.removeValue(forKey: id)?.task.cancel()
    }
  }

  // Parsing belongs to the index. Simultaneous clients share the same rebuild,
  // and a caller timing out must not cancel the other client's refresh.
  func entries(_ store: SafariStore, deadline: ContinuousClock.Instant) async throws -> [SafariItem]
  {
    try Task.checkCancellation()
    guard ContinuousClock.now < deadline else { throw ReaderError.busy }
    try store.verifyIdentity()
    guard ReaderPrivacy.status([store.url]) == .authorized else {
      indexes[store.id] = nil
      pending.removeValue(forKey: store.id)?.task.cancel()
      throw ReaderError.denied
    }
    let stamp = try ReaderPrivacy.snapshot([store.url])
    if let previous = indexes[store.id], previous.stamp == stamp { return previous.entries }
    indexes[store.id] = nil
    let build: Build
    if let existing = pending[store.id], existing.stamp == stamp {
      build = existing
    } else {
      pending.removeValue(forKey: store.id)?.task.cancel()
      guard pending.count < 4 else { throw ReaderError.busy }
      let worker = Task.detached(priority: .utility) {
        try store.verifyIdentity()
        return try Self.parse(store, deadline: .now.advanced(by: .seconds(5)))
      }
      build = Build(stamp: stamp, generation: UUID(), task: worker)
      pending[store.id] = build
      Task {
        let result = await worker.result
        if pending[store.id]?.generation == build.generation {
          pending[store.id] = nil
          if case .success(let entries) = result,
            (try? ReaderPrivacy.snapshot([store.url])) == stamp
          {
            if indexes.count >= 4 { indexes.removeAll() }
            indexes[store.id] = (stamp, entries)
          }
        }
      }
    }
    while pending[store.id]?.generation == build.generation {
      guard ContinuousClock.now < deadline else { throw ReaderError.busy }
      try await Task.sleep(for: .milliseconds(5))
    }
    try Task.checkCancellation()
    guard ContinuousClock.now < deadline, try ReaderPrivacy.snapshot([store.url]) == stamp else {
      throw ReaderError.busy
    }
    try store.verifyIdentity()
    return try await build.task.value
  }

  private static let privacyMarkers = [
    "priv", "delet", "encrypt", "lock", "trash", "hidden", "expir", "protect", "secure",
    "sensitiv", "restrict", "redact", "tombstone", "closed", "visibility", "hide",
  ]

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
    // Ordinary titled links contain a URIDictionary. Count metadata separately
    // so titles do not halve the number of bookmark nodes we can index.
    var metadataRemaining = 80_000
    func checkBudget(_ depth: Int, isBookmark: Bool) throws {
      try Task.checkCancellation()
      guard ContinuousClock.now < deadline else { throw ReaderError.busy }
      if isBookmark { remaining -= 1 } else { metadataRemaining -= 1 }
      guard remaining >= 0, metadataRemaining >= 0, depth <= 32 else { throw ReaderError.tooLarge }
    }

    // Check metadata at every level. Children are checked separately so a
    // private sibling never suppresses a public bookmark in the same folder.
    func visible(_ value: Any, depth: Int, isBookmark: Bool = false) throws -> Bool {
      try checkBudget(depth, isBookmark: isBookmark)
      if let info = value as? [String: Any] {
        for (key, child) in info {
          if isBookmark && key == "Children" { continue }
          let lower = key.lowercased()
          if privacyMarkers.contains(where: { lower.contains($0) }) { return false }
          if child is [String: Any] || child is [Any] {
            guard try visible(child, depth: depth + 1) else { return false }
          }
        }
      } else if let array = value as? [Any] {
        for child in array {
          guard try visible(child, depth: depth + 1) else { return false }
        }
      }
      return true
    }

    func walk(_ node: [String: Any], depth: Int, reading: Bool) throws {
      guard try visible(node, depth: depth, isBookmark: true) else { return }
      switch node["WebBookmarkType"] as? String {
      case "WebBookmarkTypeList":
        let list = reading || node["Title"] as? String == "com.apple.ReadingList"
        if list && store.kind != .readingList { return }
        guard let children = node["Children"] as? [[String: Any]] else { return }
        for child in children { try walk(child, depth: depth + 1, reading: list) }
      case "WebBookmarkTypeLeaf":
        guard node["Children"] == nil, reading == (store.kind == .readingList),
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
