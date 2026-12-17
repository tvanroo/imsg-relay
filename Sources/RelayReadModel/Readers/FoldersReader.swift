#if os(macOS)
  import Foundation
  import PDFKit

  /// Only picker-created bookmarks can supply roots. Bear is a separate source of
  /// protected notes and is deliberately absent from both discovery and traversal.
  struct FoldersReader: MCPScopedSourceReading {
    private let access: FoldersAccess
    private let spotlight: @Sendable (URL, ContinuousClock.Instant) -> [[String]]?

    init(
      access: FoldersAccess = FoldersAccess(),
      spotlight: @escaping @Sendable (URL, ContinuousClock.Instant) -> [[String]]? = FoldersIndex
        .candidates
    ) {
      self.access = access
      self.spotlight = spotlight
    }

    func status() async -> TCCAuthorizationStatus { .notDetermined }

    private func valid(_ selection: MCPResourceSelection) -> Bool {
      selection.fields.isEmpty && !selection.resourceIDs.isEmpty
        && selection.resourceIDs.allSatisfy {
          !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && selection.bookmarks[$0]?.isEmpty == false
        }
    }

    func status(for selection: MCPResourceSelection) async -> TCCAuthorizationStatus {
      guard !selection.resourceIDs.isEmpty else { return .notDetermined }
      guard valid(selection) else { return .denied }
      do {
        let request = MCPScopedReadRequest(
          source: .folders, selection: selection, deadline: MCPReadBudget.cutoff)
        try await FolderPermissionProbe.check(request, access: access)
        return .authorized
      } catch ReaderError.invalid {
        return .restricted
      } catch {
        return .denied
      }
    }

    private struct Key: Codable {
      let root: String
      let path: [String]
      let stamp: String
    }

    private struct Position: Codable {
      var root = 0
      var visited = 0
      var spotlightHash: String?
      var walk = FoldersWalk()
    }

    func page(_ request: MCPScopedReadRequest) async throws -> MCPScopedPage {
      try await FoldersWorker.run(request) { try collect(request) }
    }

    private func nominations(_ url: URL, deadline: ContinuousClock.Instant) -> [[String]]? {
      guard let paths = spotlight(url, deadline), (1...250).contains(paths.count) else {
        return nil
      }
      let sensitive =
        (try? url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?
        .volumeSupportsCaseSensitiveNames == true
      var seen = Set<[String]>()
      let unique = paths.filter {
        (1...32).contains($0.count) && $0.allSatisfy(FoldersAccess.validComponent)
      }.sorted { $0.lexicographicallyPrecedes($1) }.filter { parts in
        seen.insert(sensitive ? parts : parts.map { $0.lowercased() }).inserted
      }
      return unique.isEmpty ? nil : unique
    }

    private func collect(_ request: MCPScopedReadRequest) throws -> MCPScopedPage {
      let ids = request.selection.resourceIDs.sorted()
      guard request.source == .folders, valid(request.selection) else { throw ReaderError.denied }
      let stamps = try ids.map { id in
        try request.checkDeadline()
        return try access.withRoot(id, in: request.selection) { $0.itemStamp }
      }
      let snapshot = ReaderPrivacy.key(stamps.joined(), request.query ?? "")
      var position = Position()
      if let cursor = request.cursor {
        guard request.snapshot == snapshot, cursor.utf8.count <= 16384,
          let data = Data(base64Encoded: cursor),
          let saved = try? JSONDecoder().decode(Position.self, from: data),
          ids.indices.contains(saved.root), (0...10000).contains(saved.visited),
          saved.walk.stack.count <= 32,
          saved.walk.stack.allSatisfy({ $0.offset >= 0 && $0.consumed >= 0 })
        else { throw MCPErrorPayload.cursorInvalid() }
        position = saved
      }

      var records = [NormalizedSourceRecord]()
      var returned = [Key]()
      var examined = 0
      while ids.indices.contains(position.root) && examined < 250 && records.count < request.limit {
        try request.checkDeadline()
        let id = ids[position.root]
        let done = try access.withRoot(id, in: request.selection) { root in
          guard root.itemStamp == stamps[position.root] else {
            throw MCPErrorPayload.cursorInvalid()
          }
          func visit(_ path: [String], _ entry: FoldersAccess.Entry?) throws -> Bool {
            try request.checkDeadline()
            guard position.visited < 10000 else { throw ReaderError.tooLarge }
            position.visited += 1
            examined += 1
            if let entry, !entry.isDirectory,
              let result = try record(id, path, entry, request: request, detail: false),
              request.query.map({ result.matchesLiteralQuery($0) }) ?? true
            {
              records.append(result)
              returned.append(Key(root: id, path: path, stamp: entry.itemStamp))
            }
            return examined < 250 && records.count < request.limit
          }

          if position.walk.stack.isEmpty,
            let candidates = nominations(root.url, deadline: request.deadline)
          {
            let digest = ReaderPrivacy.key(
              try JSONEncoder().encode(candidates).base64EncodedString())
            guard position.visited <= candidates.count,
              position.spotlightHash == nil || position.spotlightHash == digest
            else {
              throw MCPErrorPayload.cursorInvalid()
            }
            position.spotlightHash = digest
            for path in candidates.dropFirst(position.visited) {
              if try !visit(path, root.descendant(path)) {
                return position.visited == candidates.count
              }
            }
            return true
          }
          guard position.spotlightHash == nil else { throw MCPErrorPayload.cursorInvalid() }
          var walk = position.walk
          let completed = try walk.collect(root: root, request: request, visit: visit)
          position.walk = walk
          return completed
        }
        if done { position = Position(root: position.root + 1) }
      }
      try request.checkDeadline()
      let next =
        position.root == ids.count ? nil : try JSONEncoder().encode(position).base64EncodedString()
      guard (next?.utf8.count ?? 0) <= 16384 else { throw ReaderError.tooLarge }
      requireCurrent(returned, request: request)
      return MCPScopedPage(records: records, nextCursor: next, snapshot: snapshot)
    }

    func read(rawRecordKey: String, request: MCPScopedReadRequest) async throws
      -> NormalizedSourceRecord?
    {
      guard request.source == .folders, valid(request.selection), request.selection.canReadContent,
        rawRecordKey.utf8.count <= 4096, let data = Data(base64Encoded: rawRecordKey),
        let key = try? JSONDecoder().decode(Key.self, from: data),
        request.selection.resourceIDs.contains(key.root), !key.path.isEmpty
      else { return nil }
      let result: NormalizedSourceRecord? = try await FoldersWorker.run(request) {
        try access.withRoot(key.root, in: request.selection) { root in
          guard let entry = root.descendant(key.path), !entry.isDirectory,
            entry.itemStamp == key.stamp
          else { return nil }
          return try record(key.root, key.path, entry, request: request, detail: true)
        }
      }
      if result != nil { requireCurrent([key], request: request) }
      return result
    }

    // Reopen only the returned paths under their original bookmarks. Keep neither a
    // directory descriptor nor a live security scope while the reply is queued.
    private func requireCurrent(_ keys: [Key], request: MCPScopedReadRequest) {
      guard let checks = MCPReadBudget.checks, !keys.isEmpty else { return }
      let groups = Dictionary(grouping: keys, by: \.root)
      checks.requireInput { [access] in
        try await FoldersWorker.run(request) {
          for (id, entries) in groups {
            try request.checkDeadline()
            try access.withRoot(id, in: request.selection) { root in
              for key in entries {
                try request.checkDeadline()
                guard let entry = root.descendant(key.path), !entry.isDirectory,
                  entry.itemStamp == key.stamp, entry.isCurrent
                else { throw ReaderError.busy }
              }
            }
          }
        }
      }
    }

    private func record(
      _ id: String, _ path: [String], _ entry: FoldersAccess.Entry, request: MCPScopedReadRequest,
      detail: Bool
    ) throws -> NormalizedSourceRecord? {
      let title = ReaderPrivacy.clean(entry.url.deletingPathExtension().lastPathComponent)
      guard !title.isEmpty else { return nil }
      var text: String?
      var pageRange: String?
      var truncated = false
      let format: String
      switch entry.url.pathExtension.lowercased() {
      case "md", "markdown", "txt":
        guard entry.info.st_size <= 1 << 20 else { return nil }
        format = entry.url.pathExtension.lowercased() == "txt" ? "text" : "markdown"
        if detail {
          let data = try entry.data(maxBytes: 1 << 20)
          guard !data.contains(0), let decoded = String(data: data, encoding: .utf8) else {
            return nil
          }
          text = decoded
        }
      case "pdf":
        guard entry.info.st_size <= 10 << 20 else { return nil }
        let data = try entry.data(maxBytes: 10 << 20)
        guard let pdf = PDFDocument(data: data), !pdf.isEncrypted, !pdf.isLocked,
          pdf.allowsCopying, pdf.pageCount > 0
        else { return nil }
        format = "pdf"
        if detail {
          var pages = [String]()
          var remaining = 2 << 20
          for index in 0..<min(10, pdf.pageCount) {
            try request.checkDeadline()
            guard let page = pdf.page(at: index) else { return nil }
            let extracted = page.string ?? ""
            remaining -= extracted.utf8.count + (index == 0 ? 0 : 1)
            guard remaining >= 0 else { throw ReaderError.tooLarge }
            pages.append(extracted)
          }
          pageRange = "1-\(pages.count)"
          truncated = pdf.pageCount > pages.count
          text = pages.joined(separator: "\n")
        }
      default:
        return nil
      }
      try request.checkDeadline()
      if let raw = text {
        let cleaned = try FolderTextPrivacy.clean(raw, file: entry.url, deadline: request.deadline)
        let bounded = truncateUTF8OrChars(cleaned, maxCharacters: 24576, maxUTF8Bytes: 24576)
        text = bounded.text.isEmpty ? nil : bounded.text
        truncated = truncated || bounded.truncated
      }
      let key = Key(root: id, path: path, stamp: entry.itemStamp)
      let encoder = JSONEncoder()
      encoder.outputFormatting = .sortedKeys
      let rawKey = try encoder.encode(key).base64EncodedString()
      guard entry.isCurrent, rawKey.utf8.count <= 4096 else { return nil }
      return NormalizedSourceRecord(
        source: .folders, rawRecordKey: rawKey,
        timestamp: Date(timeIntervalSince1970: Double(entry.info.st_mtimespec.tv_sec)),
        title: title, snippet: format, hasPreview: false, searchableFields: [],
        payload: .folders(format: format, text: text, pageRange: pageRange), resourceID: id,
        truncated: truncated)
    }
  }

  // Resolving a bookmark can block in macOS. Keep probes off the cooperative executor
  // and separate from PDF work. One stalled provider leaves a slot for another grant.
  private enum FolderPermissionProbe {
    private static let queue: OperationQueue = {
      let queue = OperationQueue()
      queue.maxConcurrentOperationCount = 2
      queue.qualityOfService = .userInitiated
      return queue
    }()

    static func check(_ request: MCPScopedReadRequest, access: FoldersAccess) async throws {
      try request.checkDeadline()
      let stream = AsyncThrowingStream<Void, Error> { continuation in
        let job = BlockOperation()
        job.addExecutionBlock { [weak job] in
          do {
            for id in request.selection.resourceIDs {
              guard job?.isCancelled == false else { throw CancellationError() }
              try request.checkDeadline()
              try access.withRoot(id, in: request.selection) { _ in }
            }
            try request.checkDeadline()
            continuation.yield(())
            continuation.finish()
          } catch {
            continuation.finish(throwing: error)
          }
        }
        let timer = Task {
          try await Task.sleep(until: request.deadline, clock: .continuous)
          continuation.finish(throwing: MCPErrorPayload.serviceUnavailable())
        }
        continuation.onTermination = { _ in
          job.cancel()
          timer.cancel()
        }
        queue.addOperation(job)
      }
      for try await _ in stream {
        try request.checkDeadline()
        return
      }
      throw CancellationError()
    }
  }

  /// Serialize parser work and bound the caller's wait even if an individual PDFKit
  /// operation stalls. Cancellation stops further traversal and drops late results.
  private actor FoldersWorker {
    static let shared = FoldersWorker()
    private func perform<T: Sendable>(
      _ request: MCPScopedReadRequest, _ operation: @Sendable () throws -> T
    )
      throws -> T
    {
      try request.checkDeadline()
      let value = try operation()
      try request.checkDeadline()
      return value
    }

    static func run<T: Sendable>(
      _ request: MCPScopedReadRequest,
      _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
      try request.checkDeadline()
      let stream = AsyncThrowingStream<T, Error> { continuation in
        let job = Task {
          do {
            continuation.yield(try await shared.perform(request, operation))
            continuation.finish()
          } catch {
            continuation.finish(throwing: error)
          }
        }
        let timer = Task {
          try await Task.sleep(until: request.deadline, clock: .continuous)
          continuation.finish(throwing: MCPErrorPayload.serviceUnavailable())
        }
        continuation.onTermination = { _ in
          job.cancel()
          timer.cancel()
        }
      }
      for try await value in stream {
        try request.checkDeadline()
        return value
      }
      throw CancellationError()
    }
  }
#endif
