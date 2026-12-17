import Foundation
import RelayReadModel
import Testing

@testable import RelayMCP

@Suite("Versioned catalog and authenticated grant boundary")
struct MCPExpandedCatalogTests {
  let device = "aaaa1111-1111-4111-8111-111111111111"
  let grant = "bbbb1111-1111-4111-8111-111111111111"
  let itemID = "opaque_12345678901234567890"

  @Test(
    "Both protocol dates preserve legacy discovery and explicit opt-in",
    arguments: MCPProtocolVersion.allCases)
  func discovery(version: MCPProtocolVersion) async throws {
    let service = SyntheticCatalogReader()
    for revision in [MCPCatalogRevision.legacy, .expanded, .legacy] {
      let caller: MCPCallerKind =
        revision == .legacy
        ? .local : .localAssistant(id: UUID().uuidString, catalogRevision: revision)
      let server = MCPServer(service: service, caller: caller)
      _ = await server.handleMessage(
        .object([
          "jsonrpc": .string("2.0"), "id": .int(1), "method": .string("initialize"),
          "params": .object(["protocolVersion": .string(version.rawValue)]),
        ]))
      let tools = try #require(
        await server.handleMessage(
          .object([
            "jsonrpc": .string("2.0"), "id": .int(2), "method": .string("tools/list"),
          ]))?["result"]?["tools"]?.arrayValue)
      #expect(tools.compactMap { $0["name"]?.stringValue } == MCPToolName.allCases.map(\.rawValue))
      let names = revision.sources.map { MCPJSONValue.string($0.rawValue) }
      for tool in tools[1...3] {
        #expect(tool["inputSchema"]?["properties"]?["source"]?["enum"] == .array(names))
      }
      let mediaSources = MCPJSONValue.array([.string("photos"), .string("immich")])
      for tool in tools.suffix(2) {
        #expect(tool["inputSchema"]?["properties"]?["source"]?["enum"] == mediaSources)
      }
      let cap = tools[0]["outputSchema"]?["properties"]?["sources"]?["maxItems"]
      #expect(cap == .integer(names.count))
      let details = tools[3]["outputSchema"]?["properties"]?["item"]?["oneOf"]?.arrayValue
      #expect(details?.count == names.count)
      let response = try await call(server, "sources_list")
      let entries = try #require(response["result"]?["structuredContent"]?["sources"]?.arrayValue)
      #expect(entries.map { $0["source"] } == names.map(Optional.some))
      for entry in entries {
        let expectedCount = entry["canReadContent"] == nil ? 2 : 3
        #expect(entry.objectValue?.count == expectedCount)
      }
      if revision == .legacy {
        let denied = try await call(server, "items_list", ["source": .string("mail")])
        #expect(denied["error"]?["code"] == .int(-32602))
      }
    }
  }

  @Test("Expanded detail variants require closed keys and explicit nulls")
  func actualWireDetails() async throws {
    let server = MCPServer(
      service: SyntheticCatalogReader(),
      caller: .localAssistant(
        id: UUID().uuidString, catalogRevision: .expanded))
    for source in MCPSource.allCases.filter(\.isExpanded) {
      let args: [String: MCPJSONValue] = [
        "source": .string(source.rawValue), "id": .string(itemID),
      ]
      let response = try await call(server, "item_read", args)
      let output = try #require(response["result"]?["structuredContent"])
      let text = try #require(
        response["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue)
      #expect(try MCPJSONValue.parse(text) == output)
      try MCPToolCatalog.validateOutput(output, for: .itemRead, revision: .expanded)
      #expect(throws: MCPToolValidationError.self) {
        try MCPToolCatalog.validateOutput(output, for: .itemRead)
      }
      var item = try #require(output["item"]?.objectValue)
      item["path"] = .string("unauthorized")
      #expect(throws: MCPToolValidationError.self) {
        try MCPToolCatalog.validateOutput(
          .object(["item": .object(item)]), for: .itemRead, revision: .expanded)
      }
      item["path"] = nil
      item["when"] = nil
      #expect(throws: MCPToolValidationError.self) {
        try MCPToolCatalog.validateOutput(
          .object(["item": .object(item)]), for: .itemRead, revision: .expanded)
      }
      for tool in ["photo_preview", "photos_contact_sheet"] {
        #expect(throws: MCPToolValidationError.self) {
          _ = try MCPToolCatalog.validateArguments(
            .object(["source": .string(source.rawValue)]), for: tool, revision: .expanded)
        }
      }
    }
  }

  @Test("Deny malformed grants, expanded sources in old frames and cross-source content")
  func grantDecoding() throws {
    let valid: [String: MCPJSONValue] = [
      "grantId": .string(grant), "catalogRevision": .int(2), "grantRevision": .int(7),
      "scope": .string("mcp:read"), "sources": .array([.string("mail"), .string("messages")]),
      "contentSources": .array([.string("mail")]), "timeoutMs": .int(475),
    ]
    let decoded = try #require(CloudCallPermissions.decode(valid, deviceID: device))
    #expect(decoded.budget == .milliseconds(475))
    #expect(decoded.caller.grantRevision == 7)
    #expect(decoded.caller.allowsContent(source: .mail))
    for name in valid.keys {
      var missing = valid
      missing[name] = nil
      #expect(CloudCallPermissions.decode(missing, deviceID: device) == nil)
    }
    let malformed: [(String, MCPJSONValue)] = [
      ("catalogRevision", .int(1)), ("grantId", .string("anonymous")), ("grantRevision", .int(0)),
      ("timeoutMs", .int(901)), ("timeoutMs", .int(0)), ("timeoutMs", .bool(true)),
      ("scope", .string("media:preview")), ("sources", .array([.string("mail"), .string("mail")])),
      ("sources", .array([.string("mail"), .string("private")])),
      ("contentSources", .array([.string("mail"), .string("mail")])),
      ("contentSources", .array([.string("messages")])),
      ("contentSources", .array([.string("books")])),
    ]
    for (name, value) in malformed {
      var edited = valid
      edited[name] = value
      #expect(CloudCallPermissions.decode(edited, deviceID: device) == nil)
    }
    var legacy = valid.filter { ["grantId", "scope", "sources"].contains($0.key) }
    #expect(CloudCallPermissions.decode(legacy, deviceID: device) == nil)
    legacy["sources"] = .array([.string("messages")])
    #expect(
      CloudCallPermissions.decode(legacy, deviceID: device)?.caller.catalogRevision == .legacy)
  }

  @Test("Search-only and revoked callers receive no text or structured data")
  func deniedReads() async throws {
    for revoked in [false, true] {
      let caller = MCPCallerKind.remote(
        grantID: grant, approvedSources: [.mail], previewAllowed: false, deviceID: device,
        contentSources: revoked ? [.mail] : [], catalogRevision: .expanded, grantRevision: 1)
      let server = MCPServer(service: SyntheticCatalogReader(revoke: revoked), caller: caller)
      let response = try await call(
        server, "item_read", ["source": .string("mail"), "id": .string(itemID)])
      #expect(response["result"]?["isError"] == .bool(true))
      #expect(response["result"]?["structuredContent"] == nil)
      #expect(try !response.serializedString().contains("private-marker"))
      if !revoked {
        let discovery = try await call(server, "sources_list")
        let entries = discovery["result"]?["structuredContent"]?["sources"]?.arrayValue
        #expect(entries?.count == 1)
        #expect(entries?.first?["canReadContent"] == .bool(false))
      }
    }
  }

  @Test("A permission revoked after the tool check also blocks the serialized stdio frame")
  func revokedBeforeWrite() async throws {
    let caller = MCPCallerKind.localAssistant(id: UUID().uuidString, catalogRevision: .expanded)
    let reader = SyntheticCatalogReader(finalCheck: FinalWireCheck())
    let response = try await call(
      MCPServer(service: reader, caller: caller), "item_read",
      ["source": .string("mail"), "id": .string(itemID)])
    #expect(response["result"]?["isError"] == .bool(true))
    #expect(response["result"]?["structuredContent"] == nil)
    #expect(try !response.serializedString().contains("private-marker"))
  }

  @Test("Escaped UTF-8 is truncated on character boundaries before both copies leave the Mac")
  func boundedText() async throws {
    let caller = MCPCallerKind.localAssistant(id: UUID().uuidString, catalogRevision: .expanded)
    let body = "🌎" + String(repeating: "\u{0001}", count: 24000)
    let server = MCPServer(service: SyntheticCatalogReader(body: body), caller: caller)
    let response = try await call(
      server, "item_read", ["source": .string("mail"), "id": .string(itemID)])
    #expect(try response.serializedByteCount() <= 131072)
    let sc = try #require(response["result"]?["structuredContent"])
    let text = try #require(response["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue)
    #expect(try MCPJSONValue.parse(text) == sc)
    #expect(sc["item"]?["truncated"] == .bool(true))
    #expect(sc["item"]?["bodyText"]?.stringValue?.first == "🌎")
  }

  @Test("The last byte of the final envelope determines whether a result is truncated")
  func exactWireBoundary() async throws {
    let caller = MCPCallerKind.localAssistant(id: UUID().uuidString, catalogRevision: .expanded)
    let server = MCPServer(
      service: SyntheticCatalogReader(body: String(repeating: "\u{0001}", count: 8750)),
      caller: caller)
    func envelope(_ padding: Int) async throws -> MCPJSONValue {
      try await MCPTestFixtures.callServer(
        server,
        request: [
          "jsonrpc": .string("2.0"),
          "id": .string(
            String(repeating: "\u{0001}", count: padding / 6)
              + String(repeating: "a", count: padding % 6)),
          "method": .string("tools/call"),
          "params": .object([
            "name": .string("item_read"),
            "arguments": .object(["source": .string("mail"), "id": .string(itemID)]),
          ]),
        ])
    }
    let initial = try await envelope(0)
    let remaining = 131072 - (try initial.serializedByteCount())
    try #require((1...24000).contains(remaining))
    for delta in [-1, 0, 1] {
      let response = try await envelope(remaining + delta)
      let size = try response.serializedByteCount()
      #expect(size <= 131072)
      if delta <= 0 { #expect(size == 131072 + delta) }
      #expect(response["result"]?["structuredContent"]?["item"]?["truncated"] == .bool(delta > 0))
    }
  }

  @Test(
    "Cloud projection leaves room for the gateway to restore an escaped client ID",
    arguments: MCPProtocolVersion.allCases)
  func gatewayBoundary(version: MCPProtocolVersion) async throws {
    let caller = MCPCallerKind.remote(
      grantID: grant, approvedSources: [.mail], previewAllowed: false, deviceID: device,
      contentSources: [.mail], catalogRevision: .expanded, grantRevision: 1)
    let bridgeID = MCPJSONValue.string(UUID().uuidString)
    func reply(_ length: Int) async throws -> MCPJSONValue {
      let items = (0..<25).map { index in
        MCPSummaryItem(
          source: .mail, id: "\(itemID)_\(index)", when: nil,
          title: String(repeating: "\u{0001}", count: 110),
          snippet: String(repeating: "\u{0001}", count: length), hasPreview: false)
      }
      let server = MCPServer(service: SyntheticCatalogReader(rows: items), caller: caller)
      return try await MCPTestFixtures.callServer(
        server,
        request: [
          "jsonrpc": .string("2.0"), "id": bridgeID, "method": .string("tools/call"),
          "params": .object([
            "name": .string("items_list"),
            "arguments": .object(["source": .string("mail"), "limit": .int(25)]),
          ]),
        ])
    }
    let initial = try await reply(0)
    // Each control character costs six bytes as structured content and seven in the text copy.
    let length = (131072 - (try initial.serializedByteCount())) / (25 * 13)
    try #require((1...320).contains(length))
    let response = try await reply(length)
    #expect(response["id"] == bridgeID)
    var result = try #require(response["result"]?.objectValue)
    let items = try #require(result["structuredContent"]?["items"]?.arrayValue)
    #expect(items.count == 25)
    #expect(items.allSatisfy { $0["snippet"]?.stringValue?.count == length / 2 })
    result["resultType"] = version == .v20260728 ? .string("complete") : nil
    let wire = MCPJSONValue.object([
      "jsonrpc": .string("2.0"), "id": .string(String(repeating: "\u{0001}", count: 128)),
      "result": .object(result),
    ])
    #expect(try wire.serializedByteCount() <= 131072)
  }

  @Test("A non-cooperative reader cannot hold the reply channel open")
  func hardDeadline() async {
    let start = ContinuousClock.now
    await #expect(throws: MCPTimeoutError.self) {
      try await MCPRequestDeadline.run(until: start.advanced(by: .milliseconds(25))) {
        await withCheckedContinuation { continuation in
          DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
            continuation.resume(returning: 1)
          }
        }
      }
    }
    #expect(start.duration(to: .now) < .milliseconds(700))
  }

  private func call(_ server: MCPServer, _ tool: String, _ args: [String: MCPJSONValue] = [:])
    async throws -> MCPJSONValue
  {
    try await MCPTestFixtures.callServer(
      server,
      request: [
        "jsonrpc": .string("2.0"), "id": .int(5), "method": .string("tools/call"),
        "params": .object(["name": .string(tool), "arguments": .object(args)]),
      ])
  }
}

actor FinalWireCheck {
  private var checked = false
  func verify() throws {
    guard !checked else { throw MCPErrorPayload.consentChanged() }
    checked = true
  }
}

struct SyntheticCatalogReader: ReadModelServiceProtocol {
  var revoke = false
  var body = "private-marker"
  var rows: [MCPSummaryItem] = []
  var finalCheck: FinalWireCheck?

  func makeReturnCheck(caller: MCPCallerKind) -> @Sendable () async throws -> Void {
    {
      if revoke { throw MCPErrorPayload.consentChanged() }
      try await finalCheck?.verify()
    }
  }

  func listSources(caller: MCPCallerKind) async throws -> [MCPApprovedSourceEntry] {
    MCPSource.allCases.map {
      MCPApprovedSourceEntry(source: $0, canPreview: false, canReadContent: true)
    }
  }

  func listItems(source: MCPSource, limit: Int, cursor: String?, caller: MCPCallerKind) async throws
    -> MCPItemsPage
  {
    MCPItemsPage(items: rows, nextCursor: nil)
  }

  func searchItems(
    source: MCPSource, query: String, limit: Int, cursor: String?, caller: MCPCallerKind
  ) async throws -> MCPItemsPage {
    MCPItemsPage(items: [], nextCursor: nil)
  }

  func previewPhoto(id: String, caller: MCPCallerKind) async throws -> MCPPhotoPreview {
    throw MCPErrorPayload.previewBlocked()
  }

  func readItem(source: MCPSource, id: String, caller: MCPCallerKind) async throws -> MCPItemDetail
  {
    switch source {
    case .safari:
      return .safari(
        .init(
          id: id, when: nil, title: "A", kind: "visit", domain: "example.com", sanitizedURL: nil,
          lastVisitedAt: nil))
    case .callHistory:
      return .callHistory(
        .init(
          id: id, when: nil, title: "B", service: "phone", direction: "in", outcome: "missed",
          durationSeconds: nil, participant: "•••", voicemailText: nil))
    case .whatsapp:
      return .whatsapp(
        .init(
          id: id, when: nil, title: "C", chatKind: "group", sender: "test", direction: "in",
          text: nil))
    case .mail:
      return .mail(
        .init(
          id: id, when: nil, title: "D", from: "test", mailbox: "mail", bodyText: body,
          bodyAvailable: true))
    case .podcasts:
      return .podcasts(
        .init(
          id: id, when: nil, title: "E", show: "example", lastPlayedAt: nil, positionSeconds: nil,
          saved: nil, queuePosition: nil, transcriptText: nil))
    case .books:
      return .books(
        .init(
          id: id, when: nil, title: "F", author: "test", kind: "book", highlight: nil, note: nil,
          chapter: nil))
    case .folders:
      return .folders(
        .init(id: id, when: nil, title: "G", format: "text", text: nil, pageRange: nil))
    default:
      throw MCPErrorPayload.itemUnavailable()
    }
  }
}
