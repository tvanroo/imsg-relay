import Foundation
import RelayReadModel
import Testing

@testable import RelayMCP

@Suite("Assistant read access and write isolation")
struct MCPReadOnlyContractTests {
  private func request(
    _ server: MCPServer, method: String, params: [String: MCPJSONValue] = [:]
  ) async throws -> MCPJSONValue {
    try await MCPTestFixtures.callServer(
      server,
      request: [
        "jsonrpc": .string("2.0"), "id": .int(1), "method": .string(method),
        "params": .object(params),
      ])
  }

  private func call(
    _ server: MCPServer, _ name: String, _ arguments: [String: MCPJSONValue] = [:]
  ) async throws -> MCPJSONValue {
    try await request(
      server, method: "tools/call",
      params: ["name": .string(name), "arguments": .object(arguments)])
  }

  @Test(
    "Both catalogs reject mutations through tool names, methods and extra parameters",
    arguments: MCPProtocolVersion.allCases)
  func readOnlyTools(version: MCPProtocolVersion) async throws {
    let env = try MCPTestFixtures.makeFixtureEnvironment()
    defer { try? FileManager.default.removeItem(at: env.dir) }
    let initial = env.policyStore.snapshot()
    let permitted = [
      "sources_list", "items_list", "items_search", "item_read", "photo_preview",
      "photos_contact_sheet",
    ]
    let writes = [
      "message_send", "item_edit", "item_delete", "calendar_create", "file_share",
      "shortcut_execute", "contacts_update", "mail_mark_read", "gmail_export",
    ]

    for revision in [MCPCatalogRevision.legacy, .expanded] {
      let local = MCPCallerKind.localAssistant(id: UUID().uuidString, catalogRevision: revision)
      let remote = MCPCallerKind.remote(
        grantID: UUID().uuidString, approvedSources: Set(revision.sources), previewAllowed: true,
        deviceID: UUID().uuidString, catalogRevision: revision, grantRevision: 1)
      for caller in [local, remote] {
        let server = MCPServer(service: env.service, policyStore: env.policyStore, caller: caller)
        let hello = try await request(
          server, method: "initialize", params: ["protocolVersion": .string(version.rawValue)])
        #expect(hello["result"]?["protocolVersion"] == .string(version.rawValue))
        let discovery = try await request(server, method: "tools/list")
        let tools = try #require(discovery["result"]?["tools"]?.arrayValue)
        #expect(
          tools.map { $0["name"] } == permitted.map { MCPJSONValue.string($0) as MCPJSONValue? })
        for tool in tools {
          let annotations = try #require(tool["annotations"])
          #expect(annotations["readOnlyHint"] == .bool(true))
          #expect(annotations["destructiveHint"] == .bool(false))
          #expect(tool["inputSchema"]?["additionalProperties"] == .bool(false))
        }
        for write in writes {
          let unknown = try await call(server, write)
          #expect(unknown["error"]?["code"] == .int(-32602))
          #expect(unknown["result"] == nil)
          let rpc = try await request(server, method: write)
          #expect(rpc["error"]?["code"] == .int(-32601))
          #expect(rpc["result"] == nil)
        }
        for name in permitted {
          var args: [String: MCPJSONValue] = [:]
          if name != "sources_list" { args["source"] = .string("photos") }
          if name == "items_search" { args["query"] = .string("Blue Sky") }
          if name == "item_read" || name == "photo_preview" {
            args["id"] = .string("opaque_12345678901234567890")
          }
          // Ensure a malformed base request cannot make this test pass.
          _ = try MCPToolCatalog.validateArguments(.object(args), for: name, revision: revision)
          args["action"] = .string("delete")
          let altered = try await call(server, name, args)
          #expect(altered["error"]?["code"] == .int(-32602))
          #expect(altered["result"] == nil)
        }
        let extra = try await request(
          server, method: "tools/call",
          params: ["name": .string("sources_list"), "write": .bool(true)])
        #expect(extra["error"]?["code"] == .int(-32602))
        #expect(extra["result"] == nil)
      }
    }
    #expect(env.policyStore.reload() == initial)
  }

  private func listed(_ server: MCPServer) async throws -> Set<String> {
    let result = try await call(server, "sources_list")
    let rows = try #require(result["result"]?["structuredContent"]?["sources"]?.arrayValue)
    return try Set(rows.map { row in try #require(row["source"]?.stringValue) })
  }

  private func readableID(_ server: MCPServer, _ source: String) async throws -> MCPJSONValue {
    let list = try await call(server, "items_list", ["source": .string(source)])
    let id = try #require(list["result"]?["structuredContent"]?["items"]?.arrayValue?.first?["id"])
    let read = try await call(server, "item_read", ["source": .string(source), "id": id])
    #expect(read["result"]?["structuredContent"]?["item"]?["source"] == .string(source))
    return id
  }

  private func denied(_ server: MCPServer, _ source: String, _ id: MCPJSONValue) async throws {
    let attempts: [(String, [String: MCPJSONValue])] = [
      ("items_list", ["source": .string(source)]),
      ("items_search", ["source": .string(source), "query": .string("Coffee")]),
      ("item_read", ["source": .string(source), "id": id]),
    ]
    for (name, args) in attempts {
      let reply = try await call(server, name, args)
      let result = try #require(reply["result"])
      #expect(result["isError"] == .bool(true))
      #expect(result["structuredContent"] == nil)
      let text = try #require(result["content"]?.arrayValue?.first?["text"]?.stringValue)
      #expect(try MCPJSONValue.parse(text)["code"] == .string("SOURCE_DENIED"))
    }
  }

  @Test("Identified local read choices apply immediately and leave cloud grants independent")
  func individualLegacySources() async throws {
    let env = try MCPTestFixtures.makeFixtureEnvironment(sources: [.messages, .contacts, .notes])
    defer { try? FileManager.default.removeItem(at: env.dir) }
    let first = UUID().uuidString
    let second = UUID().uuidString
    let one = MCPAssistantIdentity.local(token: first)
    let two = MCPAssistantIdentity.local(token: second)
    try env.policyStore.update {
      $0.localAssistants = ["first": one, "second": two]
      $0.remote = [.messages, .notes]
    }
    func server(_ caller: MCPCallerKind) -> MCPServer {
      MCPServer(service: env.service, policyStore: env.policyStore, caller: caller)
    }
    let messages = server(.localAssistant(id: first, catalogRevision: .expanded))
    let contacts = server(.localAssistant(id: second, catalogRevision: .expanded))
    let unknown = server(.localAssistant(id: UUID().uuidString, catalogRevision: .expanded))
    let remote = server(
      .remote(
        grantID: UUID().uuidString, approvedSources: [.notes], previewAllowed: false,
        deviceID: UUID().uuidString, catalogRevision: .legacy))
    #expect(try await listed(env.server) == ["messages", "contacts", "notes"])
    try env.policyStore.update {
      try $0.enableIndividualLocalAccess()
      try $0.setLocalReadSources([.messages], for: one)
      try $0.setLocalReadSources([.contacts], for: two)
    }
    #expect(try await listed(messages) == ["messages"])
    #expect(try await listed(contacts) == ["contacts"])
    #expect(try await listed(remote) == ["notes"])
    let messageID = try await readableID(messages, "messages")
    let contactID = try await readableID(contacts, "contacts")
    let noteID = try await readableID(remote, "notes")
    try await denied(contacts, "messages", messageID)
    try await denied(messages, "contacts", contactID)
    try await denied(messages, "notes", noteID)
    try await denied(remote, "messages", messageID)
    for unbound in [env.server, unknown] {
      #expect(try await listed(unbound).isEmpty)
      try await denied(unbound, "messages", messageID)
    }
    try env.policyStore.update { try $0.setLocalReadSources([], for: one) }
    #expect(try await listed(messages).isEmpty)
    try await denied(messages, "messages", messageID)
    _ = try await readableID(contacts, "contacts")
    _ = try await readableID(remote, "notes")
  }
}
