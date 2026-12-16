import Darwin
import Foundation
import RelayReadModel
import Testing

@testable import RelayMCP

@Suite("Local MCP socket and launcher")
struct MCPLocalSocketTests {
  @Test("Expanded callers require a canonical UUIDv4 capability")
  func credentialFormat() throws {
    let raw = UUID().uuidString
    let credential = try #require(MCPLocalAssistantCredential(token: raw))
    #expect(credential.caller.catalogRevision == .expanded)
    #expect(!credential.caller.isRemote)
    #expect(!String(describing: credential).lowercased().contains(raw.lowercased()))
    #expect(!credential.caller.fingerprint.contains(raw.lowercased()))
    for invalid in [
      "", " \(raw)", raw + "\n", raw + "\u{0}", raw.replacingOccurrences(of: "-", with: ""),
      "00000000-0000-0000-0000-000000000000",
      "11111111-1111-5111-8111-111111111111",
      "11111111-1111-4111-0111-111111111111",
    ] {
      #expect(MCPLocalAssistantCredential(token: invalid) == nil)
    }
  }

  @Test("Handshake isolates connections and cannot be injected by an old stdio proxy")
  func legacyAndExpanded() async throws {
    // Keep the path comfortably inside sockaddr_un.sun_path even on macOS.
    let dir = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let socket = dir.appendingPathComponent("mcp.sock")
    let probe = SocketProbe()
    let server = MCPLocalSocketServer(
      socketURL: socket, service: probe,
      policyStore: MCPPolicyStore(fileURL: dir.appendingPathComponent("policy.json"))
    )
    try #require(server.start())
    defer { server.stop() }
    let attributes = try FileManager.default.attributesOfItem(atPath: socket.path)
    #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)

    let first = try #require(MCPLocalAssistantCredential(token: UUID().uuidString))
    let second = try #require(MCPLocalAssistantCredential(token: UUID().uuidString))
    for credential in [nil, first, second, nil] {
      let input = Pipe()
      let output = Pipe()
      // A legacy proxy can forward arbitrary bytes, including a second UUID.
      // None of those bytes can change the caller selected at connect time.
      let injected = UUID().uuidString
      let requests = [
        injected,
        #"{"jsonrpc":"2.0","id":1,"method":"server/discover"}"#,
        #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"sources_list","arguments":{"grantId":"spoof"}}}"#,
        #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"items_list","arguments":{"source":"folders","path":"/"}}}"#,
        #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"sources_list"}}"#,
      ]
      try input.fileHandleForWriting.write(
        contentsOf: Data((requests.joined(separator: "\n") + "\n").utf8))
      try input.fileHandleForWriting.close()
      // Discovery may exceed the pipe buffer. Drain it while the proxy is writing.
      let response = Task.detached { try output.fileHandleForReading.readToEnd() ?? Data() }
      let proxied = await MCPLocalSocketClientProxy.tryRunProxy(
        socketURL: socket, credential: credential,
        inputHandle: input.fileHandleForReading, outputHandle: output.fileHandleForWriting
      )
      try output.fileHandleForWriting.close()
      let bytes = try await response.value
      try #require(proxied)
      let text = try #require(String(data: bytes, encoding: .utf8))
      #expect(!text.contains(injected))
      let responses = try text.split(separator: "\n").map { try MCPJSONValue.parse(String($0)) }
      for id in [2, 3] {
        let response = try #require(responses.first { $0["id"] == .integer(id) })
        #expect(response["error"]?["code"] == .int(-32602))
      }
      let success = try #require(responses.first { $0["id"] == .int(4) })
      #expect(success["result"]?["structuredContent"]?["sources"] == .array([]))
      let observed = await probe.lastFingerprint
      #expect(observed == (credential?.caller ?? .local).fingerprint)
    }
  }

  @Test("Invalid UTF-8, wrong versions and truncated preambles never become legacy callers")
  func malformedHandshake() async throws {
    for payload in [
      Data(repeating: 0xFF, count: 36),
      Data("00000000-0000-0000-0000-000000000000".utf8),
      Data(UUID().uuidString.utf8.prefix(35)),
    ] {
      var sockets: [Int32] = [-1, -1]
      try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
      let server = FileHandle(fileDescriptor: sockets[0], closeOnDealloc: true)
      let launcher = FileHandle(fileDescriptor: sockets[1], closeOnDealloc: true)
      try launcher.write(contentsOf: payload)
      try #require(shutdown(launcher.fileDescriptor, SHUT_WR) == 0)
      let caller = await MCPLocalSocketHandshake.handshake(read: server, write: server)
      #expect(caller == nil)
      try server.close()
      let reply = try launcher.readToEnd()
      #expect(reply == Data([2]))
      try launcher.close()
    }
  }

  @Test("A regular file at the configured socket path is left intact")
  func refuseNonSocket() async throws {
    let dir = try MCPTestFixtures.makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let socket = dir.appendingPathComponent("mcp.sock")
    let marker = Data("keep".utf8)
    try marker.write(to: socket)
    let server = MCPLocalSocketServer(
      socketURL: socket, service: SocketProbe(),
      policyStore: MCPPolicyStore(fileURL: dir.appendingPathComponent("policy.json"))
    )
    #expect(!server.start())
    #expect(await !MCPLocalSocketClientProxy.tryRunProxy(socketURL: socket))
    #expect(try Data(contentsOf: socket) == marker)
  }
}

private actor SocketProbe: ReadModelServiceProtocol {
  private(set) var lastFingerprint: String?

  func listSources(caller: MCPCallerKind) async throws -> [MCPApprovedSourceEntry] {
    lastFingerprint = caller.fingerprint
    return []
  }

  func listItems(source: MCPSource, limit: Int, cursor: String?, caller: MCPCallerKind) async throws
    -> MCPItemsPage
  {
    throw MCPErrorPayload.sourceDenied()
  }

  func searchItems(
    source: MCPSource, query: String, limit: Int, cursor: String?, caller: MCPCallerKind
  ) async throws -> MCPItemsPage {
    throw MCPErrorPayload.sourceDenied()
  }

  func readItem(source: MCPSource, id: String, caller: MCPCallerKind) async throws -> MCPItemDetail
  {
    throw MCPErrorPayload.sourceDenied()
  }

  func previewPhoto(id: String, caller: MCPCallerKind) async throws -> MCPPhotoPreview {
    throw MCPErrorPayload.sourceDenied()
  }
}
