import Foundation

/// History belongs to an individual profile. Safari's shared stores are independently
/// selectable and are never inferred from permission to read a profile.
struct SafariReader: SQLiteAccessProbing {
  let roots: [URL]
  private static let liveIndex = SafariBookmarkIndex()
  private let bookmarks: SafariBookmarkIndex

  init(roots: [URL]? = nil) {
    let library = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library")
    self.bookmarks = roots == nil ? Self.liveIndex : SafariBookmarkIndex()
    self.roots =
      roots ?? [
        library.appendingPathComponent("Safari"),
        library.appendingPathComponent("Containers/com.apple.Safari/Data/Library/Safari"),
      ]
  }

  func probeAccess(for selection: MCPResourceSelection?) async throws -> TCCAuthorizationStatus {
    let deadline = MCPReadBudget.cutoff
    if let selection {
      let selected = try permitted(selection)
      for store in selected {
        try await validate(store, deadline: deadline)
      }
      return .authorized
    }
    // The setup check needs just one usable store. A scoped probe above must
    // pass for every selected store, without parsing unrelated categories.
    var failure: Error?
    for store in stores() where ReaderPrivacy.status([store.url]) == .authorized {
      do {
        try await validate(store, deadline: deadline)
        return .authorized
      } catch {
        try Task.checkCancellation()
        failure = error
      }
    }
    if let failure { throw failure }
    let urls = roots.flatMap { root in
      [SafariKind.history, .tabs, .bookmarks].map { root.appendingPathComponent($0.filename) }
    }
    return ReaderPrivacy.status(roots + urls) == .denied || ReaderPrivacy.status(urls) == .denied
      ? .denied : .notDetermined
  }

  private func validate(_ store: SafariStore, deadline: ContinuousClock.Instant) async throws {
    try Task.checkCancellation()
    try store.verifyIdentity()
    if store.kind.saved {
      _ = try await bookmarks.entries(store, deadline: deadline)
    } else {
      _ = try store.database(deadline: deadline)
    }
    try store.verifyIdentity()
  }

  func resources() async throws -> [MCPReaderResource] {
    var result = [MCPReaderResource]()
    var problem: Error?
    for store in stores() where ReaderPrivacy.status([store.url]) == .authorized {
      try Task.checkCancellation()
      do {
        try await validate(store, deadline: .now.advanced(by: .seconds(5)))
        result.append(
          MCPReaderResource(id: store.id, title: store.title, requiredField: store.kind.rawValue))
      } catch {
        problem = error
      }
    }
    try Task.checkCancellation()
    if result.isEmpty, let problem { throw problem }
    return result
  }

  // Never combine one assistant's categories with another assistant's resource IDs.
  func approvedSavedStores(_ policy: MCPPolicySnapshot) -> [SafariStore] {
    guard policy.local.contains(.safari) else { return [] }
    let selections = policy.grants.compactMap { assistant, grant -> MCPResourceSelection? in
      if assistant.isRemote {
        guard policy.remote.contains(.safari) else { return nil }
      } else if policy.usesIndividualLocalAccess
        && !policy.localAssistants.values.contains(assistant)
      {
        return nil
      }
      guard let selection = grant.selections[.safari],
        selection.fields.isSubset(of: LiveScopedReaders.fields(for: .safari)),
        !selection.fields.isDisjoint(with: ["bookmarks", "reading_list"])
      else { return nil }
      return selection
    }
    guard !selections.isEmpty else { return [] }
    return roots.flatMap { directory in
      [SafariKind.bookmarks, .readingList].compactMap { kind -> SafariStore? in
        guard let store = SafariStore(directory: directory, kind: kind, title: ""),
          selections.contains(where: {
            $0.resourceIDs.contains(store.id) && $0.fields.contains(kind.rawValue)
          })
        else { return nil }
        return store
      }
    }
  }

  func refreshSavedStores(_ policy: MCPPolicySnapshot) async {
    let allowed = approvedSavedStores(policy)
    await bookmarks.retainOnly(Set(allowed.map(\.id)))
    for store in allowed {
      if Task.isCancelled { return }
      // A changed or unreadable file is never substituted with cached results.
      _ = try? await bookmarks.entries(store, deadline: .now.advanced(by: .seconds(5)))
    }
  }

  private func stores() -> [SafariStore] {
    var stores = [SafariStore]()
    var known = Set<String>()
    for (index, root) in roots.enumerated() {
      let suffix = index == 0 ? "" : " (app container)"
      func add(_ directory: URL, _ kind: SafariKind, _ title: String) {
        guard let store = SafariStore(directory: directory, kind: kind, title: title + suffix),
          known.insert(store.id).inserted
        else { return }
        stores.append(store)
      }
      add(root, .tabs, "Shared iCloud tabs")
      add(root, .readingList, "Shared Reading List")
      add(root, .bookmarks, "Shared bookmarks")
      add(root, .history, "Default profile history")
      let profiles = root.appendingPathComponent("Profiles")
      guard SafariStore.directoryIdentity(profiles) != nil,
        let entries = FileManager.default.enumerator(
          at: profiles, includingPropertiesForKeys: nil,
          options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants, .skipsPackageDescendants])
      else { continue }
      for case let directory as URL in entries.prefix(64) {
        let name = directory.lastPathComponent
        guard UUID(uuidString: name) != nil else { continue }
        add(directory, .history, "Profile \(name.prefix(8)) history")
      }
    }
    return stores.sorted { $0.id < $1.id }
  }

  private func selected(_ request: MCPScopedReadRequest) throws -> [SafariStore] {
    try request.checkDeadline()
    guard request.source == .safari else { throw ReaderError.denied }
    return try permitted(request.selection)
  }

  private func permitted(_ access: MCPResourceSelection) throws -> [SafariStore] {
    guard !access.resourceIDs.isEmpty, !access.exceedsLimit(for: .safari),
      !access.fields.isEmpty, access.fields.isSubset(of: LiveScopedReaders.fields(for: .safari))
    else {
      throw ReaderError.denied
    }
    let result = stores().filter {
      access.resourceIDs.contains($0.id) && access.fields.contains($0.kind.rawValue)
    }
    guard !result.isEmpty else { throw ReaderError.unavailable }
    return result
  }

  func page(_ request: MCPScopedReadRequest) async throws -> MCPScopedPage {
    let selected = try selected(request)
    let urls = selected.map(\.url)
    let snapshot = try ReaderPrivacy.snapshot(urls)
    if let expected = request.snapshot, expected != snapshot {
      throw MCPErrorPayload.cursorInvalid()
    }
    var start = 0
    var seek: SafariPosition?
    if let cursor = request.cursor {
      guard request.snapshot != nil, let data = Data(base64Encoded: cursor),
        let value = try? JSONDecoder().decode(SafariCursor.self, from: data),
        let index = selected.firstIndex(where: { $0.id == value.store })
      else { throw MCPErrorPayload.cursorInvalid() }
      start = index
      seek = value.after
    }

    var records = [NormalizedSourceRecord]()
    var remaining = 250
    let limit = min(25, max(1, request.limit))
    var cursor: SafariCursor?
    // Seek independently inside each selected store. Shared tabs and bookmarks
    // have no reliable visit timestamp, so do not synthesize a global ordering.
    outer: for store in selected.dropFirst(start) {
      try request.checkDeadline()
      if records.count == limit || remaining == 0 {
        cursor = SafariCursor(store: store.id, after: nil)
        break
      }
      let candidates = try await items(
        store, after: seek, exact: nil, limit: remaining, request: request)
      seek = nil
      for (index, item) in candidates.enumerated() {
        try request.checkDeadline()
        remaining -= 1
        if let record = item.record(store, full: request.selection.canReadContent),
          request.query.map({ record.matchesLiteralQuery($0) }) ?? true
        {
          records.append(record)
        }
        if remaining == 0 || (records.count == limit && index + 1 < candidates.count) {
          cursor = SafariCursor(store: store.id, after: item.position)
          break outer
        }
      }
    }
    try request.checkDeadline()
    guard try ReaderPrivacy.snapshot(urls) == snapshot else {
      throw MCPErrorPayload.cursorInvalid()
    }
    for store in selected { try store.requireIdentity() }
    MCPReadBudget.checks?.requireSnapshot(urls, matching: snapshot)
    return MCPScopedPage(
      records: records,
      nextCursor: try cursor.map { try JSONEncoder().encode($0).base64EncodedString() },
      snapshot: snapshot)
  }

  func read(rawRecordKey: String, request: MCPScopedReadRequest) async throws
    -> NormalizedSourceRecord?
  {
    guard request.source == .safari, request.selection.canReadContent else { return nil }
    let parts = rawRecordKey.split(separator: ":")
    guard parts.count == 3, let row = Int64(parts[1]), row > 0,
      let store = try selected(request).first(where: { $0.id == parts[0] })
    else { return nil }
    let snapshot = try ReaderPrivacy.snapshot([store.url])
    let result = try await items(store, after: nil, exact: row, limit: 1, request: request)
      .first?.record(store, full: true)
    try request.checkDeadline()
    guard result?.rawRecordKey == rawRecordKey, try ReaderPrivacy.snapshot([store.url]) == snapshot
    else { return nil }
    try store.requireIdentity()
    MCPReadBudget.checks?.requireSnapshot([store.url], matching: snapshot)
    return result
  }

  private func items(
    _ store: SafariStore, after: SafariPosition?, exact: Int64?, limit: Int,
    request: MCPScopedReadRequest
  ) async throws -> [SafariItem] {
    try store.verifyIdentity()
    if store.kind.saved {
      let entries = try await bookmarks.entries(store, deadline: request.deadline)
      if let exact {
        guard exact > 0, exact <= entries.count else { return [] }
        return [entries[Int(exact) - 1]]
      }
      let offset = after?.row ?? 0
      guard offset >= 0, offset <= entries.count else { throw MCPErrorPayload.cursorInvalid() }
      return Array(entries.dropFirst(Int(offset)).prefix(limit))
    }
    return try store.fetch(after: after, exact: exact, limit: limit, deadline: request.deadline)
  }
}

private struct SafariCursor: Codable {
  let store: String
  let after: SafariPosition?
}

struct SafariPosition: Sendable, Codable {
  let row: Int64
  let time: Double?
}

enum SafariKind: String, Sendable {
  case history, tabs, bookmarks
  case readingList = "reading_list"

  var saved: Bool { self == .readingList || self == .bookmarks }

  var filename: String {
    switch self {
    case .history: "History.db"
    case .tabs: "CloudTabs.db"
    case .readingList, .bookmarks: "Bookmarks.plist"
    }
  }
}

struct SafariStore: Sendable {
  let kind: SafariKind
  let id: String
  let url: URL
  let title: String

  init?(directory: URL, kind: SafariKind, title: String) {
    guard let identity = Self.directoryIdentity(directory) else { return nil }
    self.kind = kind
    self.url = directory.appendingPathComponent(kind.filename)
    // Bookmarks.plist is rewritten atomically. Its parent identifies the collection.
    // Databases instead have stable inodes. Replacing one requires a fresh selection.
    var collection = identity
    if !kind.saved {
      guard let info = try? ReaderPrivacy.regularFile(url) else { return nil }
      collection += "-\(info.st_dev)-\(info.st_ino)"
    }
    self.id = ReaderPrivacy.key("safari", directory.lastPathComponent, collection, kind.rawValue)
    self.title = title
  }

  func verifyIdentity() throws {
    _ = try ReaderPrivacy.regularFile(url)
    guard
      SafariStore(directory: url.deletingLastPathComponent(), kind: kind, title: title)?.id == id
    else { throw ReaderError.denied }
  }

  func requireIdentity() throws {
    try verifyIdentity()
    MCPReadBudget.checks?.requireInput { try verifyIdentity() }
  }

  static func directoryIdentity(_ directory: URL) -> String? {
    guard directory.standardizedFileURL.path == directory.resolvingSymlinksInPath().path,
      let attrs = try? FileManager.default.attributesOfItem(atPath: directory.path),
      attrs[.type] as? FileAttributeType == .typeDirectory,
      let volume = attrs[.systemNumber] as? NSNumber,
      let inode = attrs[.systemFileNumber] as? NSNumber
    else { return nil }
    return "\(volume)-\(inode)"
  }
}

extension LiveScopedReaders {
  /// App lifetime only. Foreground reads still recheck grants and file stamps.
  public static func maintainSafariIndex(policyStore: MCPPolicyStore) async {
    let reader = SafariReader()
    while !Task.isCancelled {
      let current = policyStore.snapshot()
      // Avoid disk and Safari access on Macs with no approved Safari source.
      let policy = current.local.contains(.safari) ? policyStore.freshSnapshot() : .empty
      await reader.refreshSavedStores(policy)
      do {
        try await Task.sleep(for: .seconds(60), tolerance: .seconds(5))
      } catch { return }
    }
  }
}
