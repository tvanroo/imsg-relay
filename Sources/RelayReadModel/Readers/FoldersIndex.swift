#if os(macOS)
  import CoreServices
  import Darwin
  import Foundation

  /// Spotlight can nominate files, never authorize them. The query has no user-supplied
  /// terms or body fields. A missing, slow or oversized index uses a local directory walk.
  enum FoldersIndex {
    static func candidates(_ root: URL, deadline: ContinuousClock.Instant) -> [[String]]? {
      guard !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
      let terms = ["txt", "md", "markdown", "pdf"].map { "kMDItemFSName == '*." + $0 + "'c" }
      guard let query = MDQueryCreate(nil, terms.joined(separator: " || ") as CFString, nil, nil)
      else { return nil }
      MDQuerySetSearchScope(query, [root] as CFArray, 0)
      MDQuerySetMaxCount(query, 251)
      guard MDQueryExecute(query, 0) else { return nil }
      defer { MDQueryStop(query) }
      let cutoff = min(deadline, .now.advanced(by: .milliseconds(40)))
      while !MDQueryIsGatheringComplete(query) {
        guard !Task.isCancelled, ContinuousClock.now < cutoff else { return nil }
        CFRunLoopRunInMode(.defaultMode, 0.002, true)
      }
      MDQueryDisableUpdates(query)
      let count = MDQueryGetResultCount(query)
      guard (1...250).contains(count) else { return nil }
      let base = root.pathComponents
      var paths = [[String]]()
      for index in 0..<count {
        guard !Task.isCancelled, ContinuousClock.now < cutoff,
          let raw = MDQueryGetAttributeValueOfResultAtIndex(query, kMDItemPath, index),
          let path = Unmanaged<AnyObject>.fromOpaque(raw).takeUnretainedValue() as? String
        else { return nil }
        guard path.utf8.count < Int(MAXPATHLEN), path.hasPrefix("/") else { return nil }
        let parts = (path as NSString).pathComponents
        guard parts.starts(with: base), parts.count > base.count else { continue }
        let relative = Array(parts.dropFirst(base.count))
        if relative.count <= 32, relative.allSatisfy(FoldersAccess.validComponent) {
          paths.append(relative)
        }
      }
      return paths.isEmpty ? nil : paths.sorted { $0.lexicographicallyPrecedes($1) }
    }
  }

  /// Persist only private directory position and identity, never an open descriptor or
  /// security scope. Each position holds a directory buffer offset plus a count within that buffer.
  struct FoldersWalk: Codable {
    struct Frame: Codable {
      let component: String
      let stamp: String
      var offset: Int64 = 0
      var consumed: Int = 0
    }

    var stack: [Frame] = []

    mutating func collect(
      root: FoldersAccess.Entry, request: MCPScopedReadRequest,
      visit: ([String], FoldersAccess.Entry?) throws -> Bool
    ) throws -> Bool {
      try request.checkDeadline()
      if stack.isEmpty { stack.append(Frame(component: "", stamp: root.stamp)) }
      guard stack.count <= 32, stack.first?.component == "", root.isCurrent else {
        throw MCPErrorPayload.cursorInvalid()
      }

      // Reopen the entire active branch before returning anything. A nested folder may
      // have changed even if the root and the deepest directory are unchanged.
      var streams = [DirectoryStream]()
      var replayBudget = 10000
      var directory = root
      for (depth, frame) in stack.enumerated() {
        try request.checkDeadline()
        guard directory.isDirectory, directory.stamp == frame.stamp,
          frame.offset >= 0, (0...replayBudget).contains(frame.consumed),
          frame.consumed > 0 || frame.offset == 0
        else { throw MCPErrorPayload.cursorInvalid() }
        let stream = try DirectoryStream(directory, offset: frame.offset)
        streams.append(stream)
        replayBudget -= frame.consumed
        var replay = Frame(component: frame.component, stamp: frame.stamp, offset: frame.offset)
        var last: String?
        for _ in 0..<frame.consumed {
          guard let name = try stream.next(&replay, request: request)
          else { throw MCPErrorPayload.cursorInvalid() }
          last = name
        }
        // Darwin can use a smaller initial buffer after reopening. Replay across
        // buffer boundaries, then save the current stream's actual buffer position.
        stack[depth] = replay
        if depth + 1 < stack.count {
          guard let last, last.utf8.elementsEqual(stack[depth + 1].component.utf8),
            let child = directory.descendant([last])
          else { throw MCPErrorPayload.cursorInvalid() }
          directory = child
        }
      }

      var remaining = 250
      while let stream = streams.last {
        try request.checkDeadline()
        let index = stack.count - 1
        guard stream.directory.isCurrent else { throw MCPErrorPayload.cursorInvalid() }
        guard let name = try stream.next(&stack[index], request: request) else {
          guard stream.directory.isCurrent else { throw MCPErrorPayload.cursorInvalid() }
          streams.removeLast()
          stack.removeLast()
          continue
        }
        let path = stack.dropFirst().map(\.component) + [name]
        let child = stream.directory.descendant([name])
        let descend = child?.isDirectory == true && stack.count < 32
        if descend, let child { stack.append(Frame(component: name, stamp: child.stamp)) }
        let more = try visit(path, child)
        try request.checkDeadline()
        guard (child ?? stream.directory).isCurrent else { throw MCPErrorPayload.cursorInvalid() }
        remaining -= 1
        guard more, remaining > 0 else { return false }
        if descend, let child { streams.append(try DirectoryStream(child, offset: 0)) }
      }
      return true
    }

    /// Each stream lives for one synchronous page. Save the underlying buffer start
    /// and replay just its consumed prefix, since telldir cookies expire on closedir.
    private final class DirectoryStream {
      let directory: FoldersAccess.Entry
      private let stream: UnsafeMutablePointer<DIR>
      private var bufferEnd: Int64?

      init(_ directory: FoldersAccess.Entry, offset: Int64) throws {
        self.directory = directory
        guard lseek(directory.descriptor, offset, SEEK_SET) == offset else {
          throw MCPErrorPayload.cursorInvalid()
        }
        let copy = dup(directory.descriptor)
        guard copy >= 0 else { throw ReaderError.unavailable }
        guard let stream = fdopendir(copy) else {
          close(copy)
          throw ReaderError.unavailable
        }
        self.stream = stream
      }

      deinit { closedir(stream) }

      func next(_ frame: inout Frame, request: MCPScopedReadRequest) throws -> String? {
        while true {
          try request.checkDeadline()
          errno = 0
          guard let entry = readdir(stream) else {
            guard errno == 0 else { throw ReaderError.unavailable }
            return nil
          }
          let position = lseek(directory.descriptor, 0, SEEK_CUR)
          guard position >= 0 else { throw ReaderError.unsupported }
          if let bufferEnd, position != bufferEnd {
            frame.offset = bufferEnd
            frame.consumed = 0
          }
          bufferEnd = position
          let count = Int(entry.pointee.d_namlen)
          guard let start = MemoryLayout<dirent>.offset(of: \.d_name),
            start + count <= Int(entry.pointee.d_reclen)
          else { throw ReaderError.unavailable }
          let bytes = UnsafeRawBufferPointer(start: UnsafeRawPointer(entry) + start, count: count)
          let name = String(bytes: bytes, encoding: .utf8) ?? ""
          if name == "." || name == ".." { continue }
          frame.consumed += 1
          return name
        }
      }
    }
  }
#endif
