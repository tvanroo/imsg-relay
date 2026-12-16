#if os(macOS)
  import CoreServices
  import Darwin
  import Foundation

  /// Spotlight can nominate files, never authorize them. The query has no user-supplied
  /// terms or body fields. A missing, slow or oversized index uses a local directory walk.
  enum FoldersIndex {
    static func candidates(_ root: URL, deadline: ContinuousClock.Instant) -> [[String]]? {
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
      let count = MDQueryGetResultCount(query)
      guard (1...250).contains(count) else { return nil }
      let base = root.pathComponents
      var paths = [[String]]()
      for index in 0..<count {
        guard let raw = MDQueryGetAttributeValueOfResultAtIndex(query, kMDItemPath, index),
          let path = Unmanaged<AnyObject>.fromOpaque(raw).takeUnretainedValue() as? String
        else { return nil }
        let parts = (path as NSString).pathComponents
        guard parts.starts(with: base), parts.count > base.count else { continue }
        let relative = Array(parts.dropFirst(base.count))
        if relative.allSatisfy(FoldersAccess.validComponent) { paths.append(relative) }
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
      if stack.isEmpty { stack.append(Frame(component: "", stamp: root.stamp)) }
      while let frame = stack.last {
        try request.checkDeadline()
        let path = stack.dropFirst().map(\.component)
        guard let directory = root.descendant(path), directory.isDirectory,
          directory.stamp == frame.stamp
        else { throw MCPErrorPayload.cursorInvalid() }
        let fd = directory.descriptor
        guard lseek(fd, frame.offset, SEEK_SET) == frame.offset else {
          throw MCPErrorPayload.cursorInvalid()
        }
        let (names, next) = try Self.names(fd)
        if names.isEmpty {
          stack.removeLast()
          continue
        }
        let index = stack.count - 1
        guard frame.consumed <= names.count else { throw MCPErrorPayload.cursorInvalid() }
        var descended = false
        for name in names.dropFirst(frame.consumed) {
          try request.checkDeadline()
          let child = directory.descendant([name])
          stack[index].consumed += 1
          if let child, child.isDirectory, path.count < 31 {
            stack.append(Frame(component: name, stamp: child.stamp))
            descended = true
          }
          if try !visit(path + [name], child) { return false }
          if descended { break }
        }
        guard directory.isCurrent else { throw MCPErrorPayload.cursorInvalid() }
        if !descended {
          guard next >= 0, next != frame.offset else { throw ReaderError.unsupported }
          stack[index].offset = next
          stack[index].consumed = 0
        }
      }
      return true
    }

    /// Darwin's readdir buffers a group of names. Preserve its underlying seek offset
    /// at a buffer boundary. A telldir cookie would expire when the stream closes.
    private static func names(_ descriptor: Int32) throws -> ([String], Int64) {
      let copy = dup(descriptor)
      guard copy >= 0 else { throw ReaderError.unavailable }
      guard let stream = fdopendir(copy) else {
        close(copy)
        throw ReaderError.unavailable
      }
      defer { closedir(stream) }
      var results = [String]()
      var next: Int64?
      while true {
        errno = 0
        guard let entry = readdir(stream) else {
          guard errno == 0 else { throw ReaderError.unavailable }
          break
        }
        let position = lseek(copy, 0, SEEK_CUR)
        if let next, position != next, !results.isEmpty { break }
        next = position
        let count = Int(entry.pointee.d_namlen)
        let name = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
          String(bytes: bytes.prefix(count), encoding: .utf8) ?? ""
        }
        if name != ".", name != ".." { results.append(name) }
        guard results.count <= 10000 else { throw ReaderError.tooLarge }
      }
      return (results, next ?? 0)
    }
  }
#endif
