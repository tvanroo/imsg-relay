import Foundation
import RelayCore
import RelayReadModel
import Testing

@testable import RelayMCP

@Suite("Phone history")
struct PhoneHistoryTests {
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
    return tools.compactMap { $0["name"]?.stringValue }.filter { $0.hasPrefix("phone_") }
  }

  @Test func isolatedHistory() async throws {
    let env = try MCPTestFixtures.makeFixtureEnvironment(sources: [], previewAllowed: false)
    defer { try? FileManager.default.removeItem(at: env.dir) }
    let registry = PhoneRegistry(root: env.dir.appendingPathComponent("phones"))
    let a = UUID().uuidString.lowercased()
    let b = UUID().uuidString.lowercased()
    let identity = MCPAssistantIdentity.local(token: a)
    try env.policyStore.update {
      $0.localAssistants = ["a": identity, "b": .local(token: b)]
      try $0.enableIndividualLocalAccess()
    }
    func server(_ caller: MCPCallerKind) -> MCPServer {
      MCPServer(
        service: env.service, policyStore: env.policyStore, caller: caller, phoneRegistry: registry)
    }
    let local = server(.localAssistant(id: a, catalogRevision: .expanded))
    var first = PhoneGrant(publicKey: "one", name: "test")
    first.receiving = true
    first.intake = ["android_sms", "android_photos", "android_activity", "android_location"]
    let second = PhoneGrant(publicKey: "two", name: "other")
    try registry.update(first)
    try registry.update(second)
    let dir = registry.root.appendingPathComponent("android_sms")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    for (letter, phone) in [("a", first), ("b", second)] {
      let data = try JSONSerialization.data(withJSONObject: [
        "time": 1_000_000, "device": phone.id, "text": "From test\nSample",
      ])
      try data.write(to: dir.appendingPathComponent(String(repeating: letter, count: 43) + ".json"))
    }
    #expect(try await tools(local).isEmpty)
    first.readers = [identity.digest: ["android_sms"]]
    try registry.update(first)
    #expect(try await tools(local) == ["phone_history"])
    let args: [String: MCPJSONValue] = [
      "phone": .string(first.id), "source": .string("android_sms"),
    ]
    let read = try await call(local, "phone_history", args)
    #expect(read?["records"]?.arrayValue?.count == 1)
    #expect(
      try await call(
        local, "phone_history",
        ["phone": .string(first.id), "sample": .string("test"), "source": .string("android_sms")])?[
          "sample"] == .bool(true))
    for other in [
      server(.local), server(.localAssistant(id: b, catalogRevision: .expanded)),
      server(
        .remote(
          grantID: a, approvedSources: [], previewAllowed: false, deviceID: "test",
          catalogRevision: .expanded, grantRevision: 1)),
    ] {
      #expect(try await call(other, "phone_history", args) == nil)
    }
    for source in ["android_photos", "android_activity", "android_location", "android_shared_text"]
    {
      #expect(
        try await call(
          local, "phone_history", ["phone": .string(first.id), "source": .string(source)]) == nil)
    }
    #expect(
      try await call(
        local, "phone_history", ["phone": .string(second.id), "source": .string("android_sms")])
        == nil)
    first.readers = nil
    try registry.update(first)
    #expect(try await call(local, "phone_history", args) == nil)
    #expect(try await tools(local).isEmpty)
    first.retentionDays = ["Messages": 1]
    try registry.update(first)
    #expect(try registry.history(first, category: .messages, purge: true).isEmpty)
    #expect(try registry.history(second, category: .messages).count == 1)
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 1)
  }
}
