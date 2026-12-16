import Foundation
import RelayCore
import RelayReadModel
import Testing

@testable import RelayMCP

@Suite("RelayMCP Size Caps, Policy Revocation, Timeout & Stdio Tests")
struct MCPServerGuardsTests {
  @Test("Non-media 128 KiB cap and photo preview 700,000-byte cap enforce RESULT_TOO_LARGE")
  func sizeCapsEnforced() async throws {
    let escapingPage = MCPItemsPage(
      items: (0..<25).map { idx in
        MCPSummaryItem(
          source: .notes,
          id: String(repeating: "N", count: 24) + String(format: "%02d", idx),
          when: "2026-01-01T00:00:00Z",
          title: String(repeating: "\u{0001}", count: 160),
          snippet: String(repeating: "\u{0001}", count: 320),
          hasPreview: false
        )
      },
      nextCursor: nil
    )
    let escapingMock = MockSizeCapReadModelService(
      page: escapingPage,
      previewBytes: 450_000,
      previewBase64Override: String(repeating: "A", count: 705_000)
    )
    let server = MCPServer(service: escapingMock)

    // Non-media 128 KiB (131,072 byte) cap
    let tooLargeResp = try await MCPTestFixtures.callServer(
      server,
      request: [
        "jsonrpc": .string("2.0"),
        "id": .int(1),
        "method": .string("tools/call"),
        "params": .object([
          "name": .string("items_list"),
          "arguments": .object(["source": .string("notes")]),
        ]),
      ]
    )
    #expect(tooLargeResp["result"]?["isError"] == .bool(true))
    #expect(tooLargeResp["result"]?["structuredContent"] == nil)
    let tooLargeText = try #require(
      tooLargeResp["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue)
    let tooLargePayload = try JSONDecoder().decode(
      MCPErrorPayload.self, from: Data(tooLargeText.utf8))
    #expect(tooLargePayload.code == .resultTooLarge)

    // Preview > 700,000 bytes -> RESULT_TOO_LARGE
    let oversizedPreviewResp = try await MCPTestFixtures.callServer(
      server,
      request: [
        "jsonrpc": .string("2.0"),
        "id": .int(2),
        "method": .string("tools/call"),
        "params": .object([
          "name": .string("photo_preview"),
          "arguments": .object([
            "source": .string("photos"), "id": .string(String(repeating: "P", count: 24)),
          ]),
        ]),
      ]
    )
    #expect(oversizedPreviewResp["result"]?["isError"] == .bool(true))
    #expect(oversizedPreviewResp["result"]?["structuredContent"] == nil)
    let errText = try #require(
      oversizedPreviewResp["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue)
    let errPayload = try JSONDecoder().decode(MCPErrorPayload.self, from: Data(errText.utf8))
    #expect(errPayload.code == .resultTooLarge)

    // Preview bytes > 500_000 -> PREVIEW_BLOCKED
    let blockedMock = MockSizeCapReadModelService(page: escapingPage, previewBytes: 500_001)
    let blockedServer = MCPServer(service: blockedMock)
    let blockedResp = try await MCPTestFixtures.callServer(
      blockedServer,
      request: [
        "jsonrpc": .string("2.0"),
        "id": .int(3),
        "method": .string("tools/call"),
        "params": .object([
          "name": .string("photo_preview"),
          "arguments": .object([
            "source": .string("photos"), "id": .string(String(repeating: "P", count: 24)),
          ]),
        ]),
      ]
    )
    let blockedText = try #require(
      blockedResp["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue)
    let blockedPayload = try JSONDecoder().decode(
      MCPErrorPayload.self, from: Data(blockedText.utf8))
    #expect(blockedPayload.code == .previewBlocked)

    // Exact 500,000-byte preview passes pre-egress boundary check cleanly
    let exact500kMock = MockSizeCapReadModelService(
      page: escapingPage,
      previewBytes: 500_000,
      previewBase64Override: String(repeating: "A", count: 666_668)
    )
    let exact500kServer = MCPServer(service: exact500kMock)
    let exact500kResp = try await MCPTestFixtures.callServer(
      exact500kServer,
      request: [
        "jsonrpc": .string("2.0"),
        "id": .int(4),
        "method": .string("tools/call"),
        "params": .object([
          "name": .string("photo_preview"),
          "arguments": .object([
            "source": .string("photos"), "id": .string(String(repeating: "P", count: 24)),
          ]),
        ]),
      ]
    )
    #expect(exact500kResp["result"]?["isError"] != .bool(true))
    #expect(exact500kResp["result"]?["structuredContent"]?["bytes"] == .int(500_000))
  }

  @Test("Consent revocation, TCC denial, and request timeout return structured tool errors safely")
  func consentTCCAndTimeoutErrors() async throws {
    let env = try MCPTestFixtures.makeFixtureEnvironment()
    defer { try? FileManager.default.removeItem(at: env.dir) }

    let listResp = try await MCPTestFixtures.callServer(
      env.server,
      request: [
        "jsonrpc": .string("2.0"),
        "id": .int(1),
        "method": .string("tools/call"),
        "params": .object([
          "name": .string("items_list"), "arguments": .object(["source": .string("notes")]),
        ]),
      ]
    )
    let noteID = try #require(
      listResp["result"]?["structuredContent"]?["items"]?.arrayValue?.first?["id"]?.stringValue)

    // Bump policy version externally on disk -> old note ID yields CONSENT_CHANGED
    let externalStore = MCPPolicyStore(fileURL: env.dir.appendingPathComponent("mcp-policy.json"))
    try externalStore.setLocalEnabled(.contacts, enabled: false)

    let consentResp = try await MCPTestFixtures.callServer(
      env.server,
      request: [
        "jsonrpc": .string("2.0"),
        "id": .int(2),
        "method": .string("tools/call"),
        "params": .object([
          "name": .string("item_read"),
          "arguments": .object(["source": .string("notes"), "id": .string(noteID)]),
        ]),
      ]
    )
    #expect(consentResp["result"]?["isError"] == .bool(true))
    #expect(consentResp["result"]?["structuredContent"] == nil)
    let consentErr = try JSONDecoder().decode(
      MCPErrorPayload.self,
      from: Data(
        (consentResp["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue ?? "").utf8)
    )
    #expect(consentErr.code == .consentChanged)

    // Disable notes -> SOURCE_DENIED
    try externalStore.setLocalEnabled(.notes, enabled: false)
    let deniedResp = try await MCPTestFixtures.callServer(
      env.server,
      request: [
        "jsonrpc": .string("2.0"),
        "id": .int(3),
        "method": .string("tools/call"),
        "params": .object([
          "name": .string("items_list"), "arguments": .object(["source": .string("notes")]),
        ]),
      ]
    )
    let deniedErr = try JSONDecoder().decode(
      MCPErrorPayload.self,
      from: Data(
        (deniedResp["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue ?? "").utf8)
    )
    #expect(deniedErr.code == .sourceDenied)

    // TCC denial on messages -> TCC_REQUIRED
    env.tcc.setStatus(.denied, for: .messages)
    let tccResp = try await MCPTestFixtures.callServer(
      env.server,
      request: [
        "jsonrpc": .string("2.0"),
        "id": .int(4),
        "method": .string("tools/call"),
        "params": .object([
          "name": .string("items_list"), "arguments": .object(["source": .string("messages")]),
        ]),
      ]
    )
    let tccErr = try JSONDecoder().decode(
      MCPErrorPayload.self,
      from: Data(
        (tccResp["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue ?? "").utf8)
    )
    #expect(tccErr.code == .tccRequired)
    #expect(tccErr.hint == .openPermissions)

    // Timeout propagation -> SERVICE_UNAVAILABLE and task cancelled
    let slowService = SlowReadModelService(delay: .seconds(2))
    let timeoutServer = MCPServer(
      service: slowService,
      configuration: MCPServerConfiguration(requestTimeout: .milliseconds(40))
    )
    let timeoutResp = try await MCPTestFixtures.callServer(
      timeoutServer,
      request: [
        "jsonrpc": .string("2.0"),
        "id": .int(5),
        "method": .string("tools/call"),
        "params": .object(["name": .string("sources_list")]),
      ]
    )
    let timeoutErr = try JSONDecoder().decode(
      MCPErrorPayload.self,
      from: Data(
        (timeoutResp["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue ?? "").utf8)
    )
    #expect(timeoutErr.code == .serviceUnavailable)
    #expect(await slowService.didObserveCancellation == true)
  }

  @Test("MCPStdioTransport frames UTF-8 JSON lines over pipes and exits cleanly on EOF")
  func stdioTransportFramingAndEOF() async throws {
    let env = try MCPTestFixtures.makeFixtureEnvironment()
    defer { try? FileManager.default.removeItem(at: env.dir) }

    let inputPipe = Pipe()
    let outputPipe = Pipe()
    let errorPipe = Pipe()

    let transport = MCPStdioTransport(
      server: env.server,
      inputHandle: inputPipe.fileHandleForReading,
      outputHandle: outputPipe.fileHandleForWriting,
      errorHandle: errorPipe.fileHandleForWriting,
      verbose: false
    )

    // Read concurrently so an expanded discovery response cannot fill the pipe.
    let response = Task.detached { try outputPipe.fileHandleForReading.readToEnd() ?? Data() }
    let runTask = Task {
      await transport.run()
    }

    let requests = [
      #"{"jsonrpc":"2.0","id":1,"method":"server/discover"}"#,
      #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
      #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"sources_list"}}"#,
    ]
    let payload = requests.joined(separator: "\r\n") + "\r\n"
    try inputPipe.fileHandleForWriting.write(contentsOf: Data(payload.utf8))
    try inputPipe.fileHandleForWriting.close()

    await runTask.value
    try outputPipe.fileHandleForWriting.close()
    try errorPipe.fileHandleForWriting.close()

    let outData = try await response.value
    let outText = try #require(String(data: outData, encoding: .utf8))
    let lines = outText.split(separator: "\n").map(String.init)
    try #require(lines.count == 2)

    let first = try MCPJSONValue.parse(lines[0])
    #expect(first["id"] == .int(1))
    #expect(first["result"]?["protocolVersion"] == .string("2026-07-28"))

    let second = try MCPJSONValue.parse(lines[1])
    #expect(second["id"] == .int(2))
    #expect(second["result"]?["structuredContent"]?["sources"]?.arrayValue?.count == 6)
  }

  @Test("MCPStdioTransport exits promptly when cancelled while stdin remains open")
  func stdioTransportCancellation() async throws {
    let env = try MCPTestFixtures.makeFixtureEnvironment()
    defer { try? FileManager.default.removeItem(at: env.dir) }

    let inputPipe = Pipe()
    let outputPipe = Pipe()
    let transport = MCPStdioTransport(
      server: env.server,
      inputHandle: inputPipe.fileHandleForReading,
      outputHandle: outputPipe.fileHandleForWriting
    )

    let runTask = Task {
      await transport.run()
    }
    try await Task.sleep(for: .milliseconds(30))
    runTask.cancel()
    await runTask.value

    try? inputPipe.fileHandleForWriting.close()
    try? outputPipe.fileHandleForWriting.close()
  }
}

private final class MockSizeCapReadModelService: ReadModelServiceProtocol, @unchecked Sendable {
  private let page: MCPItemsPage
  private let previewBytes: Int
  private let previewBase64Override: String?

  init(
    page: MCPItemsPage,
    previewBytes: Int = 100,
    previewBase64Override: String? = nil
  ) {
    self.page = page
    self.previewBytes = previewBytes
    self.previewBase64Override = previewBase64Override
  }

  func listSources(caller: MCPCallerKind) async throws -> [MCPApprovedSourceEntry] {
    [MCPApprovedSourceEntry(source: .notes, canPreview: false)]
  }

  func listItems(source: MCPSource, limit: Int, cursor: String?, caller: MCPCallerKind) async throws
    -> MCPItemsPage
  {
    page
  }

  func searchItems(
    source: MCPSource,
    query: String,
    limit: Int,
    cursor: String?,
    caller: MCPCallerKind
  ) async throws -> MCPItemsPage {
    page
  }

  func readItem(source: MCPSource, id: String, caller: MCPCallerKind) async throws -> MCPItemDetail
  {
    throw MCPErrorPayload.itemUnavailable()
  }

  func previewPhoto(id: String, caller: MCPCallerKind) async throws -> MCPPhotoPreview {
    MCPPhotoPreview(
      id: id,
      mimeType: "image/jpeg",
      width: 64,
      height: 64,
      bytes: previewBytes,
      base64Data: previewBase64Override
        ?? Data(repeating: 0xAA, count: min(previewBytes, 64)).base64EncodedString()
    )
  }
}

private actor SlowReadModelService: ReadModelServiceProtocol {
  private let delay: Duration
  private(set) var didObserveCancellation = false

  init(delay: Duration) {
    self.delay = delay
  }

  func listSources(caller: MCPCallerKind) async throws -> [MCPApprovedSourceEntry] {
    do {
      try await Task.sleep(for: delay)
    } catch is CancellationError {
      didObserveCancellation = true
      throw CancellationError()
    }
    return []
  }

  func listItems(source: MCPSource, limit: Int, cursor: String?, caller: MCPCallerKind) async throws
    -> MCPItemsPage
  {
    MCPItemsPage(items: [], nextCursor: nil)
  }

  func searchItems(
    source: MCPSource,
    query: String,
    limit: Int,
    cursor: String?,
    caller: MCPCallerKind
  ) async throws -> MCPItemsPage {
    MCPItemsPage(items: [], nextCursor: nil)
  }

  func readItem(source: MCPSource, id: String, caller: MCPCallerKind) async throws -> MCPItemDetail
  {
    throw MCPErrorPayload.itemUnavailable()
  }

  func previewPhoto(id: String, caller: MCPCallerKind) async throws -> MCPPhotoPreview {
    throw MCPErrorPayload.itemUnavailable()
  }
}
