import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

public final class MCPStdioTransport: @unchecked Sendable {
  private enum IncomingFrame: Sendable {
    case line(Data)
    case oversizedLine
  }

  private final class WakeupPipe: @unchecked Sendable {
    private let lock = NSLock()
    private var readFD: Int32
    private var writeFD: Int32
    private var closed = false
    private var signaled = false

    init() {
      var fds: [Int32] = [-1, -1]
      #if canImport(Darwin)
        let rc = Darwin.pipe(&fds)
      #else
        let rc = Glibc.pipe(&fds)
      #endif
      if rc == 0 {
        self.readFD = fds[0]
        self.writeFD = fds[1]
      } else {
        self.readFD = -1
        self.writeFD = -1
      }
    }

    var pollDescriptor: Int32 {
      lock.withLock { readFD }
    }

    func signal() {
      lock.withLock {
        guard !closed, !signaled, writeFD >= 0 else { return }
        signaled = true
        var byte: UInt8 = 1
        #if canImport(Darwin)
          _ = Darwin.write(writeFD, &byte, 1)
        #else
          _ = Glibc.write(writeFD, &byte, 1)
        #endif
      }
    }

    func closeAll() {
      lock.withLock {
        guard !closed else { return }
        closed = true
        if readFD >= 0 {
          #if canImport(Darwin)
            _ = Darwin.close(readFD)
          #else
            _ = Glibc.close(readFD)
          #endif
          readFD = -1
        }
        if writeFD >= 0 {
          #if canImport(Darwin)
            _ = Darwin.close(writeFD)
          #else
            _ = Glibc.close(writeFD)
          #endif
          writeFD = -1
        }
      }
    }
  }

  private let dedicated: Bool
  private let server: MCPServer
  private let inputHandle: FileHandle
  private let output: MCPStdioOutput
  private let errorHandle: FileHandle
  private let verbose: Bool
  private let maxConcurrentRequests: Int
  private let maxLineBytes: Int

  public init(
    server: MCPServer,
    inputHandle: FileHandle = .standardInput,
    outputHandle: FileHandle = .standardOutput,
    errorHandle: FileHandle = .standardError,
    verbose: Bool = false,
    maxConcurrentRequests: Int = 4,
    maxLineBytes: Int = 2 * 1024 * 1024,
    dedicated: Bool = true
  ) {
    self.dedicated = dedicated
    self.server = server
    self.inputHandle = inputHandle
    self.output = MCPStdioOutput(handle: outputHandle)
    self.errorHandle = errorHandle
    self.verbose = verbose
    self.maxConcurrentRequests = max(1, maxConcurrentRequests)
    self.maxLineBytes = max(4096, maxLineBytes)
  }

  public func run() async {
    logDiagnostic("mcp stdio transport started")
    var monitor: Task<Void, Never>?
    if dedicated, await server.startLocalNotifications() {
      monitor = Task { [server, output] in
        let signal = Data(#"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#.utf8)
        while !Task.isCancelled {
          do { try await Task.sleep(for: .seconds(2)) } catch { return }
          if await server.localAccessChanged() {
            await output.write(MCPStdioReply(signal))
          }
        }
      }
    }
    let stream = makeLineStream(inputFD: inputHandle.fileDescriptor, maxLineBytes: maxLineBytes)

    await withTaskGroup(of: Void.self) { group in
      var inFlight = 0

      for await frame in stream {
        if Task.isCancelled { break }

        switch frame {
        case .oversizedLine:
          if let errorBytes = Self.oversizedRequestEnvelopeData() {
            await output.write(MCPStdioReply(errorBytes))
          }
          logDiagnostic("rejected oversized request line")

        case .line(let lineData):
          if Self.isASCIIWhitespaceOnly(lineData) {
            continue
          }
          if Self.shouldRunSerially(lineData) || maxConcurrentRequests == 1 {
            while inFlight > 0 {
              _ = await group.next()
              inFlight -= 1
            }
            if let reply = await server.prepareLine(lineData) {
              await output.write(reply)
            }
          } else {
            while inFlight >= maxConcurrentRequests {
              _ = await group.next()
              inFlight -= 1
            }
            inFlight += 1
            group.addTask { [server] in
              if let reply = await server.prepareLine(lineData) {
                await self.output.write(reply)
              }
            }
          }
        }
      }

      if Task.isCancelled {
        group.cancelAll()
      }
      await group.waitForAll()
    }

    monitor?.cancel()
    await monitor?.value
    if monitor != nil { await server.stopLocalNotifications() }
    logDiagnostic("mcp stdio transport stopped")
  }
}

extension MCPStdioTransport {
  // MARK: - Line Streaming

  private func makeLineStream(inputFD: Int32, maxLineBytes: Int) -> AsyncStream<IncomingFrame> {
    AsyncStream { continuation in
      let wakeup = WakeupPipe()
      continuation.onTermination = { _ in
        wakeup.signal()
      }

      let thread = Thread {
        defer {
          wakeup.closeAll()
          continuation.finish()
        }

        let wakeupFD = wakeup.pollDescriptor
        var buffer = Data()
        var discardingUntilNewline = false
        let chunkSize = 65_536
        var scratch = [UInt8](repeating: 0, count: chunkSize)

        while true {
          var fds: [pollfd]
          if wakeupFD >= 0 {
            fds = [
              pollfd(fd: inputFD, events: Int16(POLLIN), revents: 0),
              pollfd(fd: wakeupFD, events: Int16(POLLIN), revents: 0),
            ]
          } else {
            fds = [pollfd(fd: inputFD, events: Int16(POLLIN), revents: 0)]
          }

          #if canImport(Darwin)
            let pollCount = Darwin.poll(&fds, nfds_t(fds.count), -1)
          #else
            let pollCount = Glibc.poll(&fds, nfds_t(fds.count), -1)
          #endif

          if pollCount < 0 {
            if errno == EINTR { continue }
            break
          }

          if fds.count > 1, (fds[1].revents & Int16(POLLIN)) != 0 {
            break
          }

          let inputRevents = fds[0].revents
          if (inputRevents & Int16(POLLERR | POLLNVAL)) != 0 {
            break
          }

          if (inputRevents & Int16(POLLIN | POLLHUP)) != 0 {
            #if canImport(Darwin)
              let bytesRead = Darwin.read(inputFD, &scratch, chunkSize)
            #else
              let bytesRead = Glibc.read(inputFD, &scratch, chunkSize)
            #endif

            if bytesRead < 0 {
              if errno == EINTR { continue }
              break
            }
            if bytesRead == 0 {
              if !discardingUntilNewline && !buffer.isEmpty {
                let finalLine = Self.stripTrailingCR(buffer)
                continuation.yield(.line(finalLine))
              }
              break
            }

            Self.consumeChunk(
              bytes: scratch[0..<bytesRead],
              buffer: &buffer,
              discardingUntilNewline: &discardingUntilNewline,
              maxLineBytes: maxLineBytes,
              emit: { continuation.yield($0) }
            )
          }
        }
      }
      thread.name = "mac-relay.mcp.stdio"
      thread.start()
    }
  }

  private static func consumeChunk(
    bytes: ArraySlice<UInt8>,
    buffer: inout Data,
    discardingUntilNewline: inout Bool,
    maxLineBytes: Int,
    emit: (IncomingFrame) -> Void
  ) {
    var cursor = bytes.startIndex
    while cursor < bytes.endIndex {
      if let newlineIndex = bytes[cursor...].firstIndex(of: 0x0A) {
        if discardingUntilNewline {
          discardingUntilNewline = false
          buffer.removeAll(keepingCapacity: true)
          emit(.oversizedLine)
        } else {
          let segment = bytes[cursor..<newlineIndex]
          if buffer.count + segment.count > maxLineBytes {
            buffer.removeAll(keepingCapacity: true)
            emit(.oversizedLine)
          } else {
            buffer.append(contentsOf: segment)
            emit(.line(stripTrailingCR(buffer)))
            buffer.removeAll(keepingCapacity: true)
          }
        }
        cursor = bytes.index(after: newlineIndex)
      } else {
        let remaining = bytes[cursor..<bytes.endIndex]
        if !discardingUntilNewline {
          if buffer.count + remaining.count > maxLineBytes {
            buffer.removeAll(keepingCapacity: true)
            discardingUntilNewline = true
          } else {
            buffer.append(contentsOf: remaining)
          }
        }
        break
      }
    }
  }

  // MARK: - Output & Helpers

  private func logDiagnostic(_ message: String) {
    guard verbose else { return }
    let line = Data("[mcp] \(message)\n".utf8)
    try? errorHandle.write(contentsOf: line)
  }

  private static func stripTrailingCR(_ data: Data) -> Data {
    guard data.last == 0x0D else { return data }
    return data.dropLast()
  }

  private static func isASCIIWhitespaceOnly(_ data: Data) -> Bool {
    data.allSatisfy { byte in
      byte == 0x20 || byte == 0x09 || byte == 0x0D || byte == 0x0A
    }
  }

  private static func shouldRunSerially(_ lineData: Data) -> Bool {
    guard let parsed = try? MCPJSONValue.parse(lineData, rejectDuplicateKeys: false),
      let method = parsed["method"]?.stringValue
    else {
      return true
    }
    switch method {
    case "server/discover", "initialize", "notifications/initialized":
      return true
    default:
      return false
    }
  }

  private static func oversizedRequestEnvelopeData() -> Data? {
    let envelope: MCPJSONValue = .object([
      "jsonrpc": .string("2.0"),
      "id": .null,
      "error": .object([
        "code": .int(-32600),
        "message": .string("Invalid Request"),
      ]),
    ])
    return try? envelope.serializedData()
  }
}
