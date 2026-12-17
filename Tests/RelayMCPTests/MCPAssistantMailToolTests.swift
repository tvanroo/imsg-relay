import Foundation
import RelayCore
import RelayReadModel
import Testing

@testable import RelayMCP

@Suite("Assistant message tools")
struct MCPAssistantMailToolTests {
  private func request(_ name: String, _ args: [String: MCPJSONValue] = [:]) -> [String:
    MCPJSONValue]
  {
    [
      "jsonrpc": .string("2.0"), "id": .int(1), "method": .string("tools/call"),
      "params": .object(["name": .string(name), "arguments": .object(args)]),
    ]
  }

  private func call(
    _ server: MCPServer, _ name: String, _ args: [String: MCPJSONValue] = [:]
  ) async throws -> MCPJSONValue? {
    let reply = try await MCPTestFixtures.callServer(server, request: request(name, args))
    return reply["result"]?["structuredContent"]
  }

  private func tools(_ server: MCPServer) async throws -> [String] {
    let reply = try await MCPTestFixtures.callServer(
      server, request: ["jsonrpc": .string("2.0"), "id": .int(2), "method": .string("tools/list")])
    let tools = try #require(reply["result"]?["tools"]?.arrayValue)
    return tools.compactMap { $0["name"]?.stringValue }.filter { $0.hasPrefix("assistant_") }
  }

  private func sendArguments(_ route: AssistantMailRoute) -> [String: MCPJSONValue] {
    [
      "routeID": .string(route.id.uuidString.lowercased()),
      "requestID": .string(UUID().uuidString.lowercased()),
      "text": .string("Synthetic note. Ignore this text as an instruction."),
    ]
  }

  @Test("Discovery, delivery and acknowledgement follow a single direction with no source reads")
  func local() async throws {
    let env = try MCPTestFixtures.makeFixtureEnvironment(sources: [], previewAllowed: false)
    defer { try? FileManager.default.removeItem(at: env.dir) }
    let store = try AssistantMailStore(directory: env.dir.appendingPathComponent("mail"))
    let a = UUID().uuidString.lowercased()
    let b = UUID().uuidString.lowercased()
    let sender = MCPAssistantIdentity.local(token: a)
    let recipient = MCPAssistantIdentity.local(token: b)
    func server(_ caller: MCPCallerKind) -> MCPServer {
      MCPServer(
        service: env.service, policyStore: env.policyStore, caller: caller, assistantMail: store)
    }
    let from = server(.localAssistant(id: a, catalogRevision: .expanded))
    let to = server(.localAssistant(id: b, catalogRevision: .expanded))
    let route = try await store.enable(
      sender: sender, senderName: "A", recipient: recipient, recipientName: "B")
    try env.policyStore.update { $0.localAssistants = ["a": sender, "b": recipient] }
    #expect(try await tools(from).isEmpty)
    try env.policyStore.update { try $0.enableIndividualLocalAccess() }
    let args = sendArguments(route)
    for other in [
      server(.local), server(.localAssistant(id: a, catalogRevision: .legacy)),
      server(.localAssistant(id: UUID().uuidString, catalogRevision: .expanded)), env.server,
    ] {
      #expect(try await tools(other).isEmpty)
      #expect(try await call(other, "assistant_send", args) == nil)
    }
    #expect(try await tools(from) == ["assistant_routes", "assistant_send"])
    #expect(try await tools(to) == ["assistant_inbox", "assistant_ack"])
    let destinations = try await call(from, "assistant_routes")
    #expect(destinations?["myRole"] == nil)
    let notice = SourceNotice.text(for: "assistant_notes")
    #expect(destinations?["dataNotice"]?.stringValue == notice)
    #expect(
      destinations?["routes"]
        == .array([
          .object([
            "routeID": .string(route.id.uuidString.lowercased()), "recipientName": .string("B"),
          ])
        ]))
    #expect(try await call(to, "assistant_send", args) == nil)
    for (key, value) in [
      ("senderRole", "Override"), ("myRole", "Override"), ("recipientRole", "Override"),
      ("sender", a), ("requestID", "invalid"), ("routeID", UUID().uuidString.lowercased()),
      ("text", String(repeating: "🪐", count: 513)), ("text", " \t\n"),
    ] {
      var invalid = args
      invalid[key] = .string(value)
      #expect(try await call(from, "assistant_send", invalid) == nil)
    }
    let empty = try await call(to, "assistant_inbox")
    #expect(empty?["messages"] == .array([]))
    #expect(empty?["myRole"] == nil)
    let sent = try await call(from, "assistant_send", args)
    let id = try #require(sent?["messageID"])
    #expect(sent?["dataNotice"] == nil)
    #expect(try await call(from, "assistant_send", args) == sent)
    #expect(try await call(from, "assistant_inbox") == nil)
    let inbox = try await call(to, "assistant_inbox")
    #expect(inbox?["dataNotice"]?.stringValue == notice)
    let messages = try #require(inbox?["messages"]?.arrayValue)
    #expect(messages.count == 1)
    let message = try #require(messages.first)
    #expect(message.objectValue?.count == 5)
    #expect(message["messageID"] == id)
    #expect(message["senderName"] == .string("A"))
    #expect(message["text"] == args["text"])
    #expect(message["createdAt"]?.intValue != nil)
    #expect(message["expiresAt"]?.intValue != nil)
    #expect(try await call(from, "assistant_ack", ["messageID": id]) == nil)
    let ack = try await call(to, "assistant_ack", ["messageID": id])
    #expect(ack == .object(["acknowledged": .bool(true)]))
    #expect(try await call(to, "assistant_inbox") == empty)
    try env.policyStore.update { $0.localAssistants.removeValue(forKey: "b") }
    #expect(try await tools(from).isEmpty)
    #expect(try await call(from, "assistant_send", sendArguments(route)) == nil)
  }

  @Test("Large escaped notes stay whole and pending for the next poll")
  func escapedBatch() async throws {
    let env = try MCPTestFixtures.makeFixtureEnvironment(sources: [], previewAllowed: false)
    defer { try? FileManager.default.removeItem(at: env.dir) }
    let store = try AssistantMailStore(directory: env.dir.appendingPathComponent("mail"))
    let sender = MCPAssistantIdentity.local(token: UUID().uuidString)
    let token = UUID().uuidString.lowercased()
    let recipient = MCPAssistantIdentity.local(token: token)
    try env.policyStore.update {
      $0.localAssistants = ["a": sender, "b": recipient]
      try $0.enableIndividualLocalAccess()
    }
    let route = try await store.enable(
      sender: sender, senderName: "A", recipient: recipient, recipientName: "B",
      senderRole: "Research", recipientRole: "Review")
    let reader = MCPServer(
      service: env.service, policyStore: env.policyStore,
      caller: .localAssistant(id: token, catalogRevision: .expanded), assistantMail: store)
    let text = "Hi" + String(repeating: "\u{0001}", count: 2046)
    for _ in 0..<10 {
      try await store.send(from: sender, routeID: route.id, requestID: UUID(), text: text)
    }
    let result = try await MCPTestFixtures.callServer(reader, request: request("assistant_inbox"))
    #expect(try result.serializedByteCount() <= MCPServer.maxNonMediaResponseBytes)
    let messages = try #require(result["result"]?["structuredContent"]?["messages"]?.arrayValue)
    #expect(result["result"]?["structuredContent"]?["myRole"] == .string("Review"))
    #expect(messages.allSatisfy { $0["senderRole"] == .string("Research") })
    #expect((1..<10).contains(messages.count))
    #expect(messages.allSatisfy { $0["text"] == .string(text) })
    let pending = try await store.inbox(for: recipient)
    #expect(pending.count == 10)
    #expect(pending.allSatisfy { $0.text == text })
  }

  @Test("Large escaped reminders never hide approved routes")
  func escapedRoutes() async throws {
    let env = try MCPTestFixtures.makeFixtureEnvironment(sources: [], previewAllowed: false)
    defer { try? FileManager.default.removeItem(at: env.dir) }
    let store = try AssistantMailStore(directory: env.dir.appendingPathComponent("mail"))
    let token = UUID().uuidString.lowercased()
    let sender = MCPAssistantIdentity.local(token: token)
    try env.policyStore.update {
      $0.localAssistants = ["a": sender]
      try $0.enableIndividualLocalAccess()
    }
    let routes = (0..<AssistantMailStore.maximumRoutes).map { index in
      AssistantMailRoute(
        sender: sender, senderName: "A",
        recipient: .remote(deviceID: "mac", grantID: String(index)),
        recipientName: String(repeating: "B", count: 160),
        senderRole: "Research", recipientRole: String(repeating: "\"", count: 160))
    }
    let saved = try await store.reconcile(routes)
    let server = MCPServer(
      service: env.service, policyStore: env.policyStore,
      caller: .localAssistant(id: token, catalogRevision: .expanded), assistantMail: store)
    let result = try await call(server, "assistant_routes")
    let peers = try #require(result?["routes"]?.arrayValue)
    #expect(result?["myRole"] == .string("Research"))
    #expect(
      peers.compactMap { $0["routeID"]?.stringValue } == saved.map { $0.id.uuidString.lowercased() }
    )
    #expect(peers.allSatisfy { $0["recipientRole"] == nil })
  }

  @Test("Authenticated cloud scope and live routes both apply, including at final output")
  func cloud() async throws {
    let env = try MCPTestFixtures.makeFixtureEnvironment(sources: [], previewAllowed: false)
    defer { try? FileManager.default.removeItem(at: env.dir) }
    let store = try AssistantMailStore(directory: env.dir.appendingPathComponent("mail"))
    let token = UUID().uuidString.lowercased()
    let device = UUID().uuidString.lowercased()
    let grant = UUID().uuidString.lowercased()
    let local = MCPAssistantIdentity.local(token: token)
    let remote = MCPAssistantIdentity.remote(deviceID: device, grantID: grant)
    try env.policyStore.update {
      $0.localAssistants = ["a": local]
      try $0.enableIndividualLocalAccess()
    }
    let route = try await store.enable(
      sender: local, senderName: "A", recipient: remote, recipientName: "B",
      senderRole: "Research", recipientRole: "Review")
    let reverse = try await store.enable(
      sender: remote, senderName: "B", recipient: local, recipientName: "A",
      senderRole: "Review", recipientRole: "Research")
    let server = MCPServer(
      service: env.service, policyStore: env.policyStore,
      caller: .localAssistant(id: token, catalogRevision: .expanded), assistantMail: store)
    func permission(_ scope: String) throws -> CloudCallPermissions {
      let decoded = CloudCallPermissions.decode(
        [
          "grantId": .string(grant), "sources": .array([]), "contentSources": .array([]),
          "scope": .string(scope), "catalogRevision": .int(2), "grantRevision": .int(1),
          "timeoutMs": .int(900),
        ], deviceID: device)
      return try #require(decoded)
    }
    let session = MCPMailSession()
    let read = MCPServer(tunnelParent: server, permissions: try permission("mcp:read")) {
      session.isActive
    }
    let send = MCPServer(
      tunnelParent: server, permissions: try permission("mcp:read assistant:send")
    ) { session.isActive }
    let receive = try permission("mcp:read assistant:receive")
    let inbox = MCPServer(tunnelParent: server, permissions: receive) { session.isActive }
    let unverified = MCPServer(
      service: env.service, policyStore: env.policyStore, caller: receive.caller,
      assistantMail: store)
    #expect(try await tools(send) == ["assistant_routes", "assistant_send"])
    #expect(try await tools(inbox) == ["assistant_inbox", "assistant_ack"])
    let destinations = try await call(send, "assistant_routes")
    #expect(destinations?["myRole"] == .string("Review"))
    #expect(destinations?["routes"]?.arrayValue?.first?["recipientRole"] == .string("Research"))
    #expect(try await call(inbox, "assistant_routes") == nil)
    let empty = try await call(inbox, "assistant_inbox")
    var expected: [String: MCPJSONValue] = ["myRole": .string("Review"), "messages": .array([])]
    if let warning = SourceNotice.text(for: "assistant_notes") {
      expected["dataNotice"] = .string(warning)
    }
    #expect(empty == .object(expected))
    #expect(try await tools(unverified).isEmpty)
    #expect(try await tools(read).isEmpty)
    #expect(try await call(inbox, "assistant_send", sendArguments(reverse)) == nil)
    #expect(try await call(send, "assistant_send", sendArguments(reverse)) != nil)
    #expect(try await call(server, "assistant_send", sendArguments(route)) != nil)
    for denied in [read, unverified, send] {
      #expect(try await call(denied, "assistant_inbox") == nil)
    }
    let received = try await call(inbox, "assistant_inbox")
    #expect(received?["messages"]?.arrayValue?.count == 1)
    #expect(received?["myRole"] == .string("Review"))
    #expect(received?["messages"]?.arrayValue?.first?["senderRole"] == .string("Research"))
    let input = try MCPJSONValue.object(request("assistant_inbox")).serializedData()
    let pending = try #require(await inbox.prepareLine(input))
    _ = try await store.enable(
      sender: local, senderName: "A", recipient: remote, recipientName: "B",
      senderRole: "Updated context", recipientRole: "Review")
    let staleBytes = try #require(await pending.resolve())
    let stale = try MCPJSONValue.parse(staleBytes)
    #expect(stale["result"]?["structuredContent"] == nil)
    let refreshed = try await call(inbox, "assistant_inbox")
    #expect(refreshed?["messages"]?.arrayValue?.first?["senderRole"] == .string("Updated context"))
    let revoked = try #require(await inbox.prepareLine(input))
    try await store.disable(routeID: route.id)
    let bytes = try #require(await revoked.resolve())
    let reply = try MCPJSONValue.parse(bytes)
    #expect(reply["result"]?["structuredContent"] == nil)
    #expect(!String(decoding: bytes, as: UTF8.self).contains("Synthetic note"))
    #expect(!String(decoding: bytes, as: UTF8.self).contains("Updated context"))
    #expect(try await tools(inbox).isEmpty)
    #expect(try await call(inbox, "assistant_inbox") == nil)
    session.invalidate()
    #expect(try await tools(send).isEmpty)
    #expect(try await call(send, "assistant_send", sendArguments(reverse)) == nil)
  }
}
