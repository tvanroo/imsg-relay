import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

struct MCPStdioReply: Sendable {
  let resolve: @Sendable () async -> Data?

  init(_ bytes: Data) {
    self.resolve = { bytes }
  }

  init(resolve: @escaping @Sendable () async -> Data?) {
    self.resolve = resolve
  }
}

/// Only the current writer may resolve a reply. An actor alone would let a
/// second check overtake the first one while it waits for authorization.
actor MCPStdioOutput {
  private let handle: FileHandle
  private var busy = false
  private var waiting: [CheckedContinuation<Void, Never>] = []

  var pendingCount: Int { waiting.count }

  init(handle: FileHandle) {
    self.handle = handle
  }

  func write(_ reply: MCPStdioReply) async {
    if busy {
      await withCheckedContinuation { waiting.append($0) }
    }
    busy = true
    defer {
      if waiting.isEmpty {
        busy = false
      } else {
        waiting.removeFirst().resume()
      }
    }
    guard await writable(), let bytes = await reply.resolve(), !Task.isCancelled,
      !bytes.isEmpty, !bytes.contains(0x0A), !bytes.contains(0x0D)
    else { return }

    var frame = bytes
    frame.append(0x0A)
    // Start the frame immediately while the pipe has room. Once started,
    // finish that same line before handing off to another writer, even if
    // cancelled. A slow reader must not block the cooperative thread pool.
    let prefix = frame.prefix(512)
    do { try handle.write(contentsOf: prefix) } catch { return }
    guard prefix.count < frame.count else { return }
    let remaining = frame.dropFirst(prefix.count)
    await withCheckedContinuation { done in
      DispatchQueue.global(qos: .utility).async { [handle] in
        try? handle.write(contentsOf: remaining)
        done.resume()
      }
    }
  }

  private func writable() async -> Bool {
    let fd = handle.fileDescriptor
    guard fd >= 0 else { return false }
    var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
    while !Task.isCancelled {
      let ready = poll(&descriptor, 1, 0)
      if ready > 0 {
        return descriptor.revents & Int16(POLLOUT) != 0
          && descriptor.revents & Int16(POLLERR | POLLHUP | POLLNVAL) == 0
      }
      if ready < 0 && errno != EINTR { return false }
      try? await Task.sleep(for: .milliseconds(10))
    }
    return false
  }
}
