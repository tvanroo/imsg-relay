import Foundation
import RelayReadModel
import Testing

@testable import RelayMCP

#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

@Suite("Queued assistant replies")
struct MCPStdioOutputTests {
  private final class Caller: @unchecked Sendable {
    private let lock = NSLock()
    private var current = MCPCallerKind.localAssistant(
      id: UUID().uuidString, catalogRevision: .expanded)

    func read() -> MCPCallerKind { lock.withLock { current } }
    func change() { lock.withLock { current = .local } }
  }

  enum Delay: CaseIterable, Sendable { case unchanged, revoked, expired, cancelled }

  @Test("The final check runs at the front of the queue", arguments: Delay.allCases)
  func delayedResponse(_ delay: Delay) async throws {
    let caller = Caller()
    let server = MCPServer(
      service: SyntheticCatalogReader(), policyReloadHandler: nil,
      callerProvider: { caller.read() },
      configuration: .init(requestTimeout: .seconds(delay == .expired ? 1 : 10)))
    let request = request(version: .v20251125)
    let reply = try #require(await server.prepareLine(try request.serializedData()))
    let pipe = Pipe()
    let writer = MCPStdioOutput(handle: pipe.fileHandleForWriting)
    let (started, start) = AsyncStream<Void>.makeStream()
    let (pending, release) = AsyncStream<Void>.makeStream()
    let first = Task {
      await writer.write(
        MCPStdioReply {
          start.finish()
          for await _ in pending {}
          return Data("1".utf8)
        })
    }
    for await _ in started {}
    let second = Task { await writer.write(reply) }
    let until = ContinuousClock.now.advanced(by: .seconds(2))
    while await writer.pendingCount == 0, ContinuousClock.now < until {
      await Task.yield()
    }
    #expect(await writer.pendingCount == 1)
    switch delay {
    case .unchanged: break
    case .revoked: caller.change()
    case .expired: try? await Task.sleep(for: .milliseconds(1010))
    case .cancelled: second.cancel()
    }
    // Drain concurrently like an MCP client. A small pipe can reject the next
    // atomic write while even the first two bytes are still buffered.
    async let received = drain(pipe.fileHandleForReading)
    release.finish()
    await first.value
    await second.value
    await writer.write(MCPStdioReply(Data("3".utf8)))
    try pipe.fileHandleForWriting.close()
    let data = try await received
    let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
    #expect(lines.first == "1")
    #expect(lines.last == "3")
    #expect(await writer.pendingCount == 0)
    if delay == .cancelled {
      #expect(lines.count == 2)
      return
    }
    try #require(lines.count == 3)
    let parsed = try MCPJSONValue.parse(String(lines[1]))
    #expect(parsed["id"] == .int(2))
    #expect(parsed["result"]?["resultType"] == nil)
    if delay == .unchanged {
      #expect(lines[1].contains("private-marker"))
    } else {
      #expect(parsed["result"]?["isError"] == .bool(true))
      #expect(parsed["result"]?["structuredContent"] == nil)
      #expect(!lines[1].contains("private-marker"))
    }
  }

  private func drain(_ reader: FileHandle) async throws -> Data {
    try await withCheckedThrowingContinuation { done in
      DispatchQueue.global(qos: .utility).async {
        done.resume(with: Result { try reader.readToEnd() ?? Data() })
      }
    }
  }

  private func request(version: MCPProtocolVersion) -> MCPJSONValue {
    .object([
      "jsonrpc": .string("2.0"), "id": .int(2), "method": .string("tools/call"),
      "params": .object([
        "_meta": .object(["io.modelcontextprotocol/protocolVersion": .string(version.rawValue)]),
        "name": .string("item_read"),
        "arguments": .object([
          "source": .string("mail"), "id": .string("opaque_12345678901234567890"),
        ]),
      ]),
    ])
  }

  private func fillPipe(_ pipe: Pipe) throws -> Int {
    let fd = pipe.fileHandleForWriting.fileDescriptor
    let prior = fcntl(fd, F_GETFL)
    try #require(prior >= 0)
    try #require(fcntl(fd, F_SETFL, prior | O_NONBLOCK) == 0)
    defer { _ = fcntl(fd, F_SETFL, prior) }
    let data = Data(repeating: 65, count: 512)
    var count = 0
    while count < 4_194_304 {
      let n = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
      if n < 0 && errno == EAGAIN {
        try #require(count > 0)
        return count
      }
      try #require(n > 0)
      count += n
    }
    throw CocoaError(.fileWriteUnknown)
  }

  @Test("A full pipe cannot hold a pre-authorized reply", arguments: MCPProtocolVersion.allCases)
  func fullOutputPipe(_ version: MCPProtocolVersion) async throws {
    let caller = Caller()
    let server = MCPServer(
      service: SyntheticCatalogReader(), policyReloadHandler: nil, callerProvider: { caller.read() }
    )
    let previous: MCPProtocolVersion = version == .v20260728 ? .v20251125 : .v20260728
    _ = await server.handleMessage(
      .object([
        "jsonrpc": .string("2.0"), "id": .int(1), "method": .string("initialize"),
        "params": .object(["protocolVersion": .string(previous.rawValue)]),
      ]))
    let reply = try #require(
      await server.prepareLine(try request(version: version).serializedData()))
    let pipe = Pipe()
    let fd = pipe.fileHandleForWriting.fileDescriptor
    let flags = fcntl(fd, F_GETFL)
    let count = try fillPipe(pipe)
    let writer = MCPStdioOutput(handle: pipe.fileHandleForWriting)
    let task = Task {
      await writer.write(reply)
      #expect((fcntl(fd, F_GETFL) & O_NONBLOCK) == (flags & O_NONBLOCK))
      try pipe.fileHandleForWriting.close()
    }
    try await Task.sleep(for: .milliseconds(60))
    caller.change()
    let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
    try await task.value
    let line = String(decoding: data.dropFirst(count), as: UTF8.self)
    #expect(!line.contains("private-marker"))
    let result = try #require(try MCPJSONValue.parse(line)["result"])
    #expect(result["isError"] == .bool(true))
    #expect(result["structuredContent"] == nil)
    #expect((result["resultType"] != nil) == (version == .v20260728))
  }
}
