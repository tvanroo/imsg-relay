import Foundation
import RelayReadModel
import Testing

@testable import RelayMCP

@Suite("Live MCP permissions")
struct MCPAccessMonitorTests {
  private func initialize(_ server: MCPServer, version: String = "2025-11-25") async throws -> Bool
  {
    let reply = try await MCPTestFixtures.callServer(
      server,
      request: [
        "jsonrpc": .string("2.0"), "id": .int(1), "method": .string("initialize"),
        "params": .object(["protocolVersion": .string(version)]),
      ])
    let guidance = try #require(reply["result"]?["instructions"]?.stringValue)
    #expect(guidance.contains("tools/list") && guidance.contains("sources_list"))
    #expect(guidance.contains("assistant_routes"))
    return reply["result"]?["capabilities"]?["tools"]?["listChanged"] == .bool(true)
  }

  private func ready(_ server: MCPServer) async {
    let response = await server.handleMessage(
      .object([
        "jsonrpc": .string("2.0"), "method": .string("notifications/initialized"),
      ]))
    #expect(response == nil)
  }

  @Test func hintsRequireDedicatedInitializedLocalSession() async throws {
    let env = try MCPTestFixtures.makeFixtureEnvironment(sources: [], previewAllowed: false)
    defer { try? FileManager.default.removeItem(at: env.dir) }
    let server = env.server
    #expect(try await !initialize(server))
    #expect(await server.startLocalNotifications())
    #expect(try await initialize(server))
    try env.policyStore.setLocalEnabled(.messages, enabled: true)
    #expect(await !server.localAccessChanged())
    await ready(server)
    #expect(await server.localAccessChanged())
    #expect(await !server.localAccessChanged())
    try env.policyStore.setRemoteEnabled(.messages, enabled: true)
    #expect(await !server.localAccessChanged())
    try env.policyStore.setLocalEnabled(.messages, enabled: false)
    #expect(await server.localAccessChanged())
    #expect(try await !initialize(server, version: "2026-07-28"))
    await ready(server)
    try env.policyStore.setLocalEnabled(.notes, enabled: true)
    #expect(await !server.localAccessChanged())
    let remote = MCPServer(
      service: env.service, policyStore: env.policyStore,
      caller: .remote(grantID: "a", approvedSources: [], previewAllowed: false))
    #expect(await !remote.startLocalNotifications())
    #expect(try await !initialize(remote))
  }

  @Test func routeChangesAffectOnlyTheParticipatingAssistant() async throws {
    let env = try MCPTestFixtures.makeFixtureEnvironment(sources: [], previewAllowed: false)
    defer { try? FileManager.default.removeItem(at: env.dir) }
    let store = try AssistantMailStore(directory: env.dir.appendingPathComponent("mail"))
    let token = UUID().uuidString.lowercased()
    let sender = MCPAssistantIdentity.local(token: token)
    let recipient = MCPAssistantIdentity.local(token: UUID().uuidString.lowercased())
    let other = MCPAssistantIdentity.local(token: UUID().uuidString.lowercased())
    try env.policyStore.update {
      $0.localAssistants = ["a": sender, "b": recipient, "c": other]
      try $0.enableIndividualLocalAccess()
    }
    let server = MCPServer(
      service: env.service, policyStore: env.policyStore,
      caller: .localAssistant(id: token, catalogRevision: .expanded), assistantMail: store)
    #expect(await server.startLocalNotifications())
    #expect(try await initialize(server))
    await ready(server)
    try await store.enable(sender: other, senderName: "C", recipient: recipient, recipientName: "B")
    #expect(await !server.localAccessChanged())
    let route = try await store.enable(
      sender: sender, senderName: "A", recipient: recipient, recipientName: "B")
    #expect(await server.localAccessChanged())
    #expect(await !server.localAccessChanged())
    try await store.disable(routeID: route.id)
    #expect(await server.localAccessChanged())
    await server.stopLocalNotifications()
    try await store.enable(
      sender: sender, senderName: "A", recipient: recipient, recipientName: "B")
    #expect(await !server.localAccessChanged())
  }

  @Test func initializedPipeReceivesOnlyTheStandardChangeSignal() async throws {
    let env = try MCPTestFixtures.makeFixtureEnvironment(sources: [], previewAllowed: false)
    defer { try? FileManager.default.removeItem(at: env.dir) }
    let input = Pipe()
    let output = Pipe()
    let transport = MCPStdioTransport(
      server: env.server, inputHandle: input.fileHandleForReading,
      outputHandle: output.fileHandleForWriting)
    let run = Task { await transport.run() }
    defer {
      run.cancel()
      try? input.fileHandleForWriting.close()
    }
    let frames = [
      #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#,
      #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
    ]
    try input.fileHandleForWriting.write(
      contentsOf: Data((frames.joined(separator: "\n") + "\n").utf8))
    let reader = output.fileHandleForReading
    let deadline = ContinuousClock.now.advanced(by: .seconds(7))
    var buffer = Data()
    func nextFrame() async throws -> MCPJSONValue {
      while ContinuousClock.now < deadline {
        if let index = buffer.firstIndex(of: 10) {
          let value = try MCPJSONValue.parse(Data(buffer[..<index]))
          buffer.removeSubrange(...index)
          return value
        }
        var descriptor = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
        if poll(&descriptor, 1, 0) > 0 {
          buffer.append(reader.availableData)
        } else {
          try await Task.sleep(for: .milliseconds(20))
        }
      }
      throw CocoaError(.fileReadUnknown)
    }
    let response = try await nextFrame()
    #expect(response["result"]?["capabilities"]?["tools"]?["listChanged"] == .bool(true))
    try env.policyStore.setLocalEnabled(.notes, enabled: true)
    let signal = try await nextFrame()
    #expect(
      signal
        == .object([
          "jsonrpc": .string("2.0"), "method": .string("notifications/tools/list_changed"),
        ]))
    try input.fileHandleForWriting.close()
    await run.value
  }
}
