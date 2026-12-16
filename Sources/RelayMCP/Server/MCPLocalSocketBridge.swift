import Foundation
import RelayReadModel

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

/// Local owner-only (`0600`) Unix domain socket server hosted by `Mac Relay.app`.
///
/// Local MCP harnesses (Antigravity, Codex, Claude Desktop, Cursor, etc.) spawn
/// `imsg mcp` as a child process, which may lack `Mac Relay.app`'s macOS Keychain ACLs
/// (e.g. Immich API key), Local Network privacy permission, or TCC grants (Full Disk
/// Access, Photos, Contacts). Proxying local stdio MCP calls through this socket lets
/// every local harness reuse `Mac Relay.app`'s live permissions and warm caches safely.
public final class MCPLocalSocketServer: @unchecked Sendable {
  private let socketURL: URL
  private let service: any ReadModelServiceProtocol
  private let policyStore: MCPPolicyStore
  private let configuration: MCPServerConfiguration
  private let lock = NSLock()
  private var listenFD: Int32 = -1
  private var acceptThread: Thread?
  private var stopped = false

  public init(
    socketURL: URL,
    service: any ReadModelServiceProtocol,
    policyStore: MCPPolicyStore,
    configuration: MCPServerConfiguration = MCPServerConfiguration()
  ) {
    self.socketURL = socketURL
    self.service = service
    self.policyStore = policyStore
    self.configuration = configuration
  }

  deinit {
    stop()
  }

  @discardableResult
  public func start() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard listenFD < 0 else { return true }
    stopped = false

    let parentDir = socketURL.deletingLastPathComponent()
    try? FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

    let path = socketURL.path
    var addr = sockaddr_un()
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
    let pathBytes = Array(path.utf8)
    guard pathBytes.count < maxLen else { return false }

    #if canImport(Darwin)
      _ = Darwin.unlink(path)
      let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    #else
      _ = Glibc.unlink(path)
      let fd = Glibc.socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
    #endif
    guard fd >= 0 else { return false }

    addr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
      rawBuf.initializeMemory(as: UInt8.self, repeating: 0)
      for (idx, byte) in pathBytes.enumerated() {
        rawBuf[idx] = byte
      }
    }

    let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
    let bindResult = withUnsafePointer(to: &addr) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
        #if canImport(Darwin)
          Darwin.bind(fd, sockPtr, addrLen)
        #else
          Glibc.bind(fd, sockPtr, addrLen)
        #endif
      }
    }
    guard bindResult == 0 else {
      Self.closeFD(fd)
      return false
    }

    #if canImport(Darwin)
      _ = Darwin.chmod(path, 0o600)
      let listenResult = Darwin.listen(fd, 16)
    #else
      _ = Glibc.chmod(path, 0o600)
      let listenResult = Glibc.listen(fd, 16)
    #endif
    guard listenResult == 0 else {
      Self.closeFD(fd)
      Self.unlinkPath(path)
      return false
    }

    self.listenFD = fd
    let thread = Thread { [weak self] in
      self?.acceptLoop(listenFD: fd)
    }
    thread.name = "com.mac-relay.mcp-local-socket"
    thread.qualityOfService = .userInitiated
    self.acceptThread = thread
    thread.start()
    return true
  }

  public func stop() {
    let fdToClose: Int32
    lock.lock()
    stopped = true
    fdToClose = listenFD
    listenFD = -1
    acceptThread = nil
    lock.unlock()

    if fdToClose >= 0 {
      #if canImport(Darwin)
        _ = Darwin.shutdown(fdToClose, SHUT_RDWR)
      #else
        _ = Glibc.shutdown(fdToClose, Int32(SHUT_RDWR))
      #endif
      Self.closeFD(fdToClose)
      Self.unlinkPath(socketURL.path)
    }
  }

  private func acceptLoop(listenFD: Int32) {
    while true {
      var clientAddr = sockaddr_storage()
      var clientLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
      let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
          #if canImport(Darwin)
            Darwin.accept(listenFD, sockPtr, &clientLen)
          #else
            Glibc.accept(listenFD, sockPtr, &clientLen)
          #endif
        }
      }
      if clientFD < 0 {
        let isStopped = lock.withLock { stopped }
        if isStopped || errno == EBADF || errno == EINVAL {
          break
        }
        if errno == EINTR {
          continue
        }
        usleep(50_000)
        continue
      }

      guard Self.isSameUserPeer(clientFD) else {
        Self.closeFD(clientFD)
        continue
      }

      #if canImport(Darwin)
        var one: Int32 = 1
        _ = Darwin.setsockopt(
          clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let dupFD = Darwin.dup(clientFD)
      #else
        let dupFD = Glibc.dup(clientFD)
      #endif
      guard dupFD >= 0 else {
        Self.closeFD(clientFD)
        continue
      }

      let readHandle = FileHandle(fileDescriptor: clientFD, closeOnDealloc: true)
      let writeHandle = FileHandle(fileDescriptor: dupFD, closeOnDealloc: true)
      let service = self.service
      let policyStore = self.policyStore
      let configuration = self.configuration

      Task.detached(priority: .userInitiated) {
        let server = MCPServer(
          service: service,
          policyStore: policyStore,
          caller: .local,
          configuration: configuration
        )
        let transport = MCPStdioTransport(
          server: server,
          inputHandle: readHandle,
          outputHandle: writeHandle
        )
        await transport.run()
        try? readHandle.close()
        try? writeHandle.close()
      }
    }
  }

  private static func isSameUserPeer(_ fd: Int32) -> Bool {
    #if canImport(Darwin)
      var euid: uid_t = 0
      var egid: gid_t = 0
      guard Darwin.getpeereid(fd, &euid, &egid) == 0 else { return false }
      return euid == Darwin.geteuid()
    #else
      return true
    #endif
  }

  private static func closeFD(_ fd: Int32) {
    #if canImport(Darwin)
      _ = Darwin.close(fd)
    #else
      _ = Glibc.close(fd)
    #endif
  }

  private static func unlinkPath(_ path: String) {
    #if canImport(Darwin)
      _ = Darwin.unlink(path)
    #else
      _ = Glibc.unlink(path)
    #endif
  }
}

/// Transparent stdio-to-Unix-socket proxy used by `imsg mcp` when `Mac Relay.app` is running.
public enum MCPLocalSocketClientProxy {
  /// Attempts to connect to `socketURL` and proxy `inputHandle` <-> socket <-> `outputHandle`.
  /// Returns `true` if connected and proxied to completion, or `false` if the socket is unavailable
  /// (so the caller can fall back to running `MCPServer` in-process).
  public static func tryRunProxy(
    socketURL: URL,
    inputHandle: FileHandle = .standardInput,
    outputHandle: FileHandle = .standardOutput
  ) async -> Bool {
    let path = socketURL.path
    var addr = sockaddr_un()
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
    let pathBytes = Array(path.utf8)
    guard pathBytes.count < maxLen else { return false }

    #if canImport(Darwin)
      let sockFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    #else
      let sockFD = Glibc.socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
    #endif
    guard sockFD >= 0 else { return false }

    addr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
      rawBuf.initializeMemory(as: UInt8.self, repeating: 0)
      for (idx, byte) in pathBytes.enumerated() {
        rawBuf[idx] = byte
      }
    }

    let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
    let connectResult = withUnsafePointer(to: &addr) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
        #if canImport(Darwin)
          Darwin.connect(sockFD, sockPtr, addrLen)
        #else
          Glibc.connect(sockFD, sockPtr, addrLen)
        #endif
      }
    }
    guard connectResult == 0 else {
      closeFD(sockFD)
      return false
    }

    #if canImport(Darwin)
      var one: Int32 = 1
      _ = Darwin.setsockopt(
        sockFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    #endif

    let inFD = inputHandle.fileDescriptor
    let outFD = outputHandle.fileDescriptor

    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let group = DispatchGroup()

      // Pump stdin -> socket
      group.enter()
      DispatchQueue.global(qos: .userInitiated).async {
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
          let n = readFD(inFD, &buffer, buffer.count)
          if n > 0 {
            if !writeAll(fd: sockFD, buffer: buffer, count: n) {
              break
            }
          } else if n == 0 {
            #if canImport(Darwin)
              _ = Darwin.shutdown(sockFD, SHUT_WR)
            #else
              _ = Glibc.shutdown(sockFD, Int32(SHUT_WR))
            #endif
            break
          } else if errno == EINTR {
            continue
          } else {
            break
          }
        }
        group.leave()
      }

      // Pump socket -> stdout
      group.enter()
      DispatchQueue.global(qos: .userInitiated).async {
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
          let n = readFD(sockFD, &buffer, buffer.count)
          if n > 0 {
            if !writeAll(fd: outFD, buffer: buffer, count: n) {
              break
            }
          } else if n == 0 {
            break
          } else if errno == EINTR {
            continue
          } else {
            break
          }
        }
        group.leave()
      }

      group.notify(queue: .global(qos: .userInitiated)) {
        closeFD(sockFD)
        continuation.resume()
      }
    }

    return true
  }

  private static func readFD(_ fd: Int32, _ buffer: inout [UInt8], _ count: Int) -> Int {
    #if canImport(Darwin)
      return Darwin.read(fd, &buffer, count)
    #else
      return Glibc.read(fd, &buffer, count)
    #endif
  }

  private static func writeAll(fd: Int32, buffer: [UInt8], count: Int) -> Bool {
    var written = 0
    while written < count {
      let n = buffer.withUnsafeBytes { rawBuf -> Int in
        guard let base = rawBuf.baseAddress else { return -1 }
        let ptr = base.advanced(by: written)
        #if canImport(Darwin)
          return Darwin.write(fd, ptr, count - written)
        #else
          return Glibc.write(fd, ptr, count - written)
        #endif
      }
      if n > 0 {
        written += n
      } else if n < 0 && errno == EINTR {
        continue
      } else {
        return false
      }
    }
    return true
  }

  private static func closeFD(_ fd: Int32) {
    #if canImport(Darwin)
      _ = Darwin.close(fd)
    #else
      _ = Glibc.close(fd)
    #endif
  }
}
