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
    while await writable() {
      guard let bytes = await reply.resolve(), !Task.isCancelled,
        !bytes.isEmpty, !bytes.contains(0x0A), !bytes.contains(0x0D)
      else { return }

      var frame = bytes
      frame.append(0x0A)
      // POLLOUT is advisory. A full Darwin pipe can still report readiness.
      // If no byte was accepted, repeat the authorization check after waiting.
      guard let count = startFrame(frame) else { return }
      if count == 0 {
        try? await Task.sleep(for: .milliseconds(10))
        continue
      }
      guard count < frame.count else { return }
      // Finish a started line before releasing the writer, even on cancellation.
      let remaining = frame.dropFirst(count)
      await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
        DispatchQueue.global(qos: .utility).async { [handle] in
          defer { done.resume() }
          let fd = handle.fileDescriptor
          let flags = fcntl(fd, F_GETFL)
          guard flags >= 0 else { return }
          let nonblocking = flags & O_NONBLOCK != 0
          if nonblocking && fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) < 0 { return }
          defer { if nonblocking { _ = fcntl(fd, F_SETFL, flags) } }
          try? handle.write(contentsOf: remaining)
        }
      }
      return
    }
  }

  private func startFrame(_ frame: Data) -> Int? {
    let fd = handle.fileDescriptor
    let flags = fcntl(fd, F_GETFL)
    guard flags >= 0 else { return nil }
    let blocking = flags & O_NONBLOCK == 0
    if blocking && fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0 { return nil }
    defer { if blocking { _ = fcntl(fd, F_SETFL, flags) } }
    // Keep the initial write within the POSIX minimum atomic pipe size.
    let count = frame.withUnsafeBytes { buffer in
      #if canImport(Darwin)
        Darwin.write(fd, buffer.baseAddress, min(512, buffer.count))
      #else
        Glibc.write(fd, buffer.baseAddress, min(512, buffer.count))
      #endif
    }
    if count > 0 { return count }
    if count < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) { return 0 }
    return nil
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
