import Foundation
import RelayReadModel

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

/// Launcher-only bearer capability. The app stores the identity hash and checks
/// current approval separately on each request. Never place the token in argv.
public struct MCPLocalAssistantCredential: Sendable, CustomStringConvertible {
  fileprivate let token: String
  public var description: String { "Local MCP assistant credential (redacted)" }
  public var caller: MCPCallerKind { .localAssistant(id: token, catalogRevision: .expanded) }

  public init?(token: String) {
    guard token.utf8.count == 36, let id = UUID(uuidString: token),
      id.uuid.6 >> 4 == 4, id.uuid.8 >> 6 == 2,
      id.uuidString.lowercased() == token.lowercased()
    else { return nil }
    self.token = id.uuidString.lowercased()
  }
}

enum MCPLocalSocketHandshake {
  // An unbound socket always speaks legacy JSON-RPC. A launcher explicitly opts in
  // via the kernel-provided peer address, which old proxies cannot set via stdin.
  // This random path is only a version signal, never an identity or a credential.
  static let launcherPrefix = "/tmp/mac-relay-mcp2-"

  static func address(_ path: String) -> sockaddr_un? {
    var addr = sockaddr_un()
    guard path.utf8.count < MemoryLayout.size(ofValue: addr.sun_path),
      !path.utf8.contains(0)
    else { return nil }
    addr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: path.utf8) }
    return addr
  }

  static func bindSocket(_ fd: Int32, path: String) -> Bool {
    guard var addr = address(path) else { return false }
    return withUnsafePointer(to: &addr) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
      }
    }
  }

  static func markLauncher(_ fd: Int32) -> Bool {
    let path = launcherPrefix + UUID().uuidString
    guard bindSocket(fd, path: path) else { return false }
    // The address remains attached to the descriptor after unlink.
    return unlink(path) == 0
  }

  static func isPrivateSocket(_ path: String) -> Bool {
    var info = stat()
    return lstat(path, &info) == 0 && info.st_uid == geteuid()
      && (info.st_mode & S_IFMT) == S_IFSOCK && (info.st_mode & 0o777) == 0o600
  }

  // Read exactly the preamble, without consuming any following JSON-RPC bytes.
  // Never block the accept loop or the cooperative Swift executor on a stalled peer.
  static func receive(_ count: Int, from fd: Int32) async -> [UInt8]? {
    await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async {
        var bytes = [UInt8](repeating: 0, count: count)
        var offset = 0
        let deadline = DispatchTime.now() + .seconds(2)
        while offset < count {
          let now = DispatchTime.now()
          guard now < deadline else { return continuation.resume(returning: nil) }
          let timeout = Int32((deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000)
          var waiter = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
          let ready = poll(&waiter, 1, timeout)
          if ready < 0 && errno == EINTR { continue }
          guard ready > 0 else { return continuation.resume(returning: nil) }
          let n = bytes.withUnsafeMutableBytes { raw in
            recv(fd, raw.baseAddress?.advanced(by: offset), count - offset, 0)
          }
          if n < 0 && errno == EINTR { continue }
          guard n > 0 else { return continuation.resume(returning: nil) }
          offset += n
        }
        continuation.resume(returning: bytes)
      }
    }
  }

  static func handshake(read: FileHandle, write: FileHandle) async -> MCPCallerKind? {
    // A previous Mac app never sends this acknowledgement, so an old server
    // cannot accidentally receive a credential as a JSON-RPC frame.
    do { try write.write(contentsOf: Data([2])) } catch { return nil }
    guard let bytes = await receive(36, from: read.fileDescriptor),
      let token = String(bytes: bytes, encoding: .utf8)
    else { return nil }
    return MCPLocalAssistantCredential(token: token)?.caller
  }
}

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
  private let localPairing: MCPLocalPairing?
  private let assistantMail: AssistantMailStore?
  private let configuration: MCPServerConfiguration
  private let lock = NSLock()
  private var listenFD: Int32 = -1
  private var acceptThread: Thread?
  private var stopped = false

  public init(
    socketURL: URL,
    service: any ReadModelServiceProtocol,
    policyStore: MCPPolicyStore,
    configuration: MCPServerConfiguration = MCPServerConfiguration(),
    assistantMail: AssistantMailStore? = nil,
    localPairing: MCPLocalPairing? = nil
  ) {
    self.localPairing = localPairing
    self.assistantMail = assistantMail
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
    var existing = stat()
    if lstat(path, &existing) == 0 {
      guard MCPLocalSocketHandshake.isPrivateSocket(path), unlink(path) == 0 else { return false }
    } else if errno != ENOENT {
      return false
    }

    #if canImport(Darwin)
      let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    #else
      let fd = Glibc.socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
    #endif
    guard fd >= 0 else { return false }
    guard MCPLocalSocketHandshake.bindSocket(fd, path: path) else {
      Self.closeFD(fd)
      return false
    }

    guard chmod(path, 0o600) == 0, MCPLocalSocketHandshake.isPrivateSocket(path),
      listen(fd, 16) == 0
    else {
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

  public var isRunning: Bool { lock.withLock { listenFD >= 0 && !stopped } }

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
      if MCPLocalSocketHandshake.isPrivateSocket(socketURL.path) { Self.unlinkPath(socketURL.path) }
    }
  }

  private func acceptLoop(listenFD: Int32) {
    while true {
      var clientAddr = sockaddr_un()
      var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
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
      let assistantMail = self.assistantMail
      let localPairing = self.localPairing

      let isLauncher = withUnsafeBytes(of: &clientAddr.sun_path) {
        $0.starts(with: MCPLocalSocketHandshake.launcherPrefix.utf8)
      }
      Task.detached(priority: .userInitiated) {
        defer {
          try? readHandle.close()
          try? writeHandle.close()
        }
        let caller: MCPCallerKind
        if isLauncher {
          guard
            let negotiated = await MCPLocalSocketHandshake.handshake(
              read: readHandle, write: writeHandle)
          else { return }
          caller = negotiated
        } else {
          caller = .local
        }
        let server = MCPServer(
          service: service,
          policyStore: policyStore,
          caller: caller,
          configuration: configuration, assistantMail: assistantMail, localPairing: localPairing
        )
        let transport = MCPStdioTransport(
          server: server,
          inputHandle: readHandle,
          outputHandle: writeHandle, dedicated: isLauncher
        )
        await transport.run()
      }
    }
  }

  fileprivate static func isSameUserPeer(_ fd: Int32) -> Bool {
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
    credential: MCPLocalAssistantCredential? = nil,
    inputHandle: FileHandle = .standardInput,
    outputHandle: FileHandle = .standardOutput
  ) async -> Bool {
    let path = socketURL.path
    guard MCPLocalSocketHandshake.isPrivateSocket(path),
      var addr = MCPLocalSocketHandshake.address(path)
    else { return false }

    #if canImport(Darwin)
      let sockFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    #else
      let sockFD = Glibc.socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
    #endif
    guard sockFD >= 0 else { return false }

    if credential != nil && !MCPLocalSocketHandshake.markLauncher(sockFD) {
      closeFD(sockFD)
      return false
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
    guard connectResult == 0, MCPLocalSocketServer.isSameUserPeer(sockFD) else {
      closeFD(sockFD)
      return false
    }

    #if canImport(Darwin)
      var one: Int32 = 1
      _ = Darwin.setsockopt(
        sockFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    #endif

    if let credential {
      let bytes = Array(credential.token.utf8)
      guard await MCPLocalSocketHandshake.receive(1, from: sockFD) == [2],
        writeAll(fd: sockFD, buffer: bytes, count: bytes.count)
      else {
        closeFD(sockFD)
        return false
      }
    }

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
