import Foundation
import ImageIO
import RelayCore
import RelayReadModel
import Testing

@testable import RelayMCP

@Suite("RelayMCP Protocol & Tool Execution Tests")
struct MCPServerTests {
  @Test(
    "2026-07-28 server/discover advertises tools only, validates _meta, and includes resultType=complete"
  )
  func protocol2026DiscoverAndMeta() async throws {
    let env = try MCPTestFixtures.makeFixtureEnvironment()
    defer { try? FileManager.default.removeItem(at: env.dir) }

    let discoverResp = try await MCPTestFixtures.callServer(
      env.server,
      request: [
        "jsonrpc": .string("2.0"),
        "id": .int(1),
        "method": .string("server/discover"),
        "params": .object([
          "_meta": .object([
            "io.modelcontextprotocol/protocolVersion": .string("2026-07-28"),
            "io.modelcontextprotocol/clientCapabilities": .object([:]),
          ])
        ]),
      ]
    )

    let result = try #require(discoverResp["result"]?.objectValue)
    #expect(result["resultType"] == .string("complete"))
    #expect(result["protocolVersion"] == .string("2026-07-28"))
    #expect(
      result["serverInfo"] == .object(["name": .string("Mac Relay"), "version": .string("0.22.0")]))

    let caps = try #require(result["capabilities"]?.objectValue)
    #expect(Set(caps.keys) == ["tools"])

    // Unsupported version in _meta returns -32022 with supportedVersions
    let unsupportedResp = try await MCPTestFixtures.callServer(
      env.server,
      request: [
        "jsonrpc": .string("2.0"),
        "id": .int(2),
        "method": .string("tools/list"),
        "params": .object([
          "_meta": .object([
            "io.modelcontextprotocol/protocolVersion": .string("2024-01-01"),
            "io.modelcontextprotocol/clientCapabilities": .object([:]),
          ])
        ]),
      ]
    )
    let errObj = try #require(unsupportedResp["error"]?.objectValue)
    #expect(errObj["code"] == .int(-32022))
    let supported = try #require(errObj["data"]?["supportedVersions"]?.arrayValue)
    #expect(supported == [.string("2026-07-28"), .string("2025-11-25")])

    // Non-object clientCapabilities returns -32602
    let badCapsResp = try await MCPTestFixtures.callServer(
      env.server,
      request: [
        "jsonrpc": .string("2.0"),
        "id": .int(3),
        "method": .string("tools/list"),
        "params": .object([
          "_meta": .object([
            "io.modelcontextprotocol/protocolVersion": .string("2026-07-28"),
            "io.modelcontextprotocol/clientCapabilities": .string("bad"),
          ])
        ]),
      ]
    )
    #expect(badCapsResp["error"]?["code"] == .int(-32602))
  }

  @Test("Strict require2026Meta enforces per-request _meta keys on 2026-07-28 calls")
  func strict2026MetaRequirement() async throws {
    let env = try MCPTestFixtures.makeFixtureEnvironment()
    defer { try? FileManager.default.removeItem(at: env.dir) }

    let strictServer = MCPServer(
      service: env.service,
      policyStore: env.policyStore,
      caller: .local,
      configuration: MCPServerConfiguration(require2026Meta: true)
    )

    let missingMeta = try await MCPTestFixtures.callServer(
      strictServer,
      request: [
        "jsonrpc": .string("2.0"),
        "id": .int(1),
        "method": .string("tools/list"),
      ]
    )
    #expect(missingMeta["error"]?["code"] == .int(-32602))

    let withMeta = try await MCPTestFixtures.callServer(
      strictServer,
      request: [
        "jsonrpc": .string("2.0"),
        "id": .int(2),
        "method": .string("tools/list"),
        "params": .object([
          "_meta": .object([
            "io.modelcontextprotocol/protocolVersion": .string("2026-07-28"),
            "io.modelcontextprotocol/clientCapabilities": .object([:]),
          ])
        ]),
      ]
    )
    #expect(withMeta["result"]?["resultType"] == .string("complete"))
  }

  @Test("2025-11-25 legacy compatibility supports initialize, notifications/initialized, and ping")
  func legacy2025Compatibility() async throws {
    let env = try MCPTestFixtures.makeFixtureEnvironment()
    defer { try? FileManager.default.removeItem(at: env.dir) }

    let initResp = try await MCPTestFixtures.callServer(
      env.server,
      request: [
        "jsonrpc": .string("2.0"),
        "id": .string("init-1"),
        "method": .string("initialize"),
        "params": .object([
          "protocolVersion": .string("2025-11-25"),
          "capabilities": .object([:]),
          "clientInfo": .object(["name": .string("legacy-client"), "version": .string("1.0")]),
        ]),
      ]
    )

    let initResult = try #require(initResp["result"]?.objectValue)
    #expect(initResp["id"] == .string("init-1"))
    #expect(initResult["protocolVersion"] == .string("2025-11-25"))
    #expect(initResult["resultType"] == nil)
    let initCaps = try #require(initResult["capabilities"]?.objectValue)
    #expect(Set(initCaps.keys) == ["tools"])

    let notifLine = try MCPJSONValue.object([
      "jsonrpc": .string("2.0"),
      "method": .string("notifications/initialized"),
    ]).serializedString()
    #expect(await env.server.handleLine(notifLine) == nil)
    #expect(await env.server.hasInitializedNotification == true)

    let pingResp = try await MCPTestFixtures.callServer(
      env.server,
      request: ["jsonrpc": .string("2.0"), "id": .int(2), "method": .string("ping")]
    )
    #expect(pingResp["result"] == .object([:]))

    let listResp = try await MCPTestFixtures.callServer(
      env.server,
      request: ["jsonrpc": .string("2.0"), "id": .int(3), "method": .string("tools/list")]
    )
    #expect(listResp["result"]?["resultType"] == nil)
    #expect(listResp["result"]?["tools"]?.arrayValue?.count == 6)
  }
}

// MARK: - Tool execution and validation

extension MCPServerTests {
  @Test(
    "All 5 tools execute end-to-end with valid structuredContent, OTP redaction, and photo preview")
  func allFiveToolsEndToEnd() async throws {
    let env = try MCPTestFixtures.makeFixtureEnvironment()
    defer { try? FileManager.default.removeItem(at: env.dir) }

    let listResp = try await MCPTestFixtures.callServer(
      env.server,
      request: ["jsonrpc": .string("2.0"), "id": .int(1), "method": .string("tools/list")]
    )
    let toolNames = listResp["result"]?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue }
    #expect(
      toolNames == [
        "sources_list", "items_list", "items_search", "item_read", "photo_preview",
        "photos_contact_sheet",
      ])

    let sourcesResp = try await MCPTestFixtures.callServer(
      env.server,
      request: [
        "jsonrpc": .string("2.0"),
        "id": .int(2),
        "method": .string("tools/call"),
        "params": .object(["name": .string("sources_list")]),
      ]
    )
    let sourcesStructured = try #require(sourcesResp["result"]?["structuredContent"])
    try MCPToolCatalog.validateOutput(sourcesStructured, for: .sourcesList)
    #expect(sourcesStructured["sources"]?.arrayValue?.count == 6)
    #expect(sourcesResp["result"]?["resultType"] == .string("complete"))

    let msgsResp = try await MCPTestFixtures.callServer(
      env.server,
      request: [
        "jsonrpc": .string("2.0"),
        "id": .int(3),
        "method": .string("tools/call"),
        "params": .object([
          "name": .string("items_list"),
          "arguments": .object(["source": .string("messages"), "limit": .int(10)]),
        ]),
      ]
    )
    let msgsStructured = try #require(msgsResp["result"]?["structuredContent"])
    try MCPToolCatalog.validateOutput(msgsStructured, for: .itemsList)
    let msgItems = try #require(msgsStructured["items"]?.arrayValue)
    #expect(msgItems.count == 1)
    #expect(msgItems[0]["snippet"]?.stringValue?.contains("Coffee") == true)
    #expect(msgsStructured["nextCursor"] == .null)
    let msgText = try #require(
      msgsResp["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue)
    #expect(try MCPJSONValue.parse(msgText) == msgsStructured)

    let otpSearch = try await MCPTestFixtures.callServer(
      env.server,
      request: [
        "jsonrpc": .string("2.0"),
        "id": .int(4),
        "method": .string("tools/call"),
        "params": .object([
          "name": .string("items_search"),
          "arguments": .object(["source": .string("messages"), "query": .string("492817")]),
        ]),
      ]
    )
    #expect(otpSearch["result"]?["structuredContent"]?["items"]?.arrayValue?.isEmpty == true)

    let literalSearch = try await MCPTestFixtures.callServer(
      env.server,
      request: [
        "jsonrpc": .string("2.0"),
        "id": .int(5),
        "method": .string("tools/call"),
        "params": .object([
          "name": .string("items_search"),
          "arguments": .object(["source": .string("messages"), "query": .string("[ref#12]")]),
        ]),
      ]
    )
    #expect(literalSearch["result"]?["structuredContent"]?["items"]?.arrayValue?.count == 1)

    for sourceName in ["messages", "photos", "notes", "voice_memos", "contacts"] {
      let listCall = try await MCPTestFixtures.callServer(
        env.server,
        request: [
          "jsonrpc": .string("2.0"),
          "id": .int(10),
          "method": .string("tools/call"),
          "params": .object([
            "name": .string("items_list"),
            "arguments": .object(["source": .string(sourceName)]),
          ]),
        ]
      )
      let itemID = try #require(
        listCall["result"]?["structuredContent"]?["items"]?.arrayValue?.first?["id"]?.stringValue)
      let readCall = try await MCPTestFixtures.callServer(
        env.server,
        request: [
          "jsonrpc": .string("2.0"),
          "id": .int(11),
          "method": .string("tools/call"),
          "params": .object([
            "name": .string("item_read"),
            "arguments": .object(["source": .string(sourceName), "id": .string(itemID)]),
          ]),
        ]
      )
      let readStructured = try #require(readCall["result"]?["structuredContent"])
      try MCPToolCatalog.validateOutput(readStructured, for: .itemRead)
      #expect(readStructured["item"]?["source"] == .string(sourceName))

      if sourceName == "photos" {
        let previewCall = try await MCPTestFixtures.callServer(
          env.server,
          request: [
            "jsonrpc": .string("2.0"),
            "id": .int(12),
            "method": .string("tools/call"),
            "params": .object([
              "name": .string("photo_preview"),
              "arguments": .object(["source": .string("photos"), "id": .string(itemID)]),
            ]),
          ]
        )
        let previewResult = try #require(previewCall["result"]?.objectValue)
        let previewStructured = try #require(previewResult["structuredContent"])
        try MCPToolCatalog.validateOutput(previewStructured, for: .photoPreview)
        let content = try #require(previewResult["content"]?.arrayValue)
        let warning = SourceNotice.text(for: sourceName)
        #expect(content.count == (warning == nil ? 1 : 2))
        #expect(previewStructured["dataNotice"]?.stringValue == warning)
        #expect(content.dropFirst().first?["text"]?.stringValue == warning)
        #expect(content[0]["type"] == .string("image"))
        #expect(content[0]["mimeType"] == .string("image/jpeg"))
        let b64 = try #require(content[0]["data"]?.stringValue)
        let decoded = try #require(Data(base64Encoded: b64))
        #expect(decoded.count == Int(previewStructured["bytes"]?.intValue ?? -1))
        let imgSource = try #require(CGImageSourceCreateWithData(decoded as CFData, nil))
        let props = CGImageSourceCopyPropertiesAtIndex(imgSource, 0, nil) as? [CFString: Any]
        #expect(props?[kCGImagePropertyExifDictionary] != nil)
      }
    }
  }

  @Test("Strict argument validation and JSON-RPC error codes reject malformed requests safely")
  func argumentAndJSONRPCValidation() async throws {
    let env = try MCPTestFixtures.makeFixtureEnvironment()
    defer { try? FileManager.default.removeItem(at: env.dir) }

    let parseErr = try MCPJSONValue.parse(#require(await env.server.handleLine("{bad")))
    #expect(parseErr["error"]?["code"] == .int(-32700))

    let dupErr = try MCPJSONValue.parse(
      #require(await env.server.handleLine(#"{"jsonrpc":"2.0","id":1,"id":2,"method":"ping"}"#)))
    #expect(dupErr["error"]?["code"] == .int(-32700))

    let badVersion = try await MCPTestFixtures.callServer(
      env.server,
      request: ["jsonrpc": .string("1.0"), "id": .int(1), "method": .string("ping")]
    )
    #expect(badVersion["error"]?["code"] == .int(-32600))

    let unknownMethod = try await MCPTestFixtures.callServer(
      env.server,
      request: ["jsonrpc": .string("2.0"), "id": .int(1), "method": .string("prompts/list")]
    )
    #expect(unknownMethod["error"]?["code"] == .int(-32601))

    let invalidArgs: [[String: MCPJSONValue]] = [
      ["name": .string("unknown_tool")],
      ["name": .string("sources_list"), "arguments": .object(["extra": .bool(true)])],
      ["name": .string("items_list"), "arguments": .object(["source": .string("invalid")])],
      [
        "name": .string("items_list"),
        "arguments": .object(["source": .string("messages"), "limit": .int(0)]),
      ],
      [
        "name": .string("items_list"),
        "arguments": .object(["source": .string("messages"), "limit": .int(26)]),
      ],
      [
        "name": .string("items_list"),
        "arguments": .object(["source": .string("messages"), "limit": .double(10.5)]),
      ],
      [
        "name": .string("items_list"),
        "arguments": .object(["source": .string("messages"), "cursor": .string("short")]),
      ],
      [
        "name": .string("items_list"),
        "arguments": .object([
          "source": .string("messages"), "cursor": .string("bad!chars$1234567890"),
        ]),
      ],
      [
        "name": .string("items_search"),
        "arguments": .object(["source": .string("messages"), "query": .string("   \t\n")]),
      ],
      [
        "name": .string("item_read"),
        "arguments": .object(["source": .string("notes"), "id": .string("too-short")]),
      ],
      [
        "name": .string("photo_preview"),
        "arguments": .object([
          "source": .string("messages"), "id": .string(String(repeating: "a", count: 24)),
        ]),
      ],
    ]

    for (idx, params) in invalidArgs.enumerated() {
      let resp = try await MCPTestFixtures.callServer(
        env.server,
        request: [
          "jsonrpc": .string("2.0"),
          "id": .int(Int64(idx + 100)),
          "method": .string("tools/call"),
          "params": .object(params),
        ]
      )
      #expect(resp["error"]?["code"] == .int(-32602), "Expected -32602 for case \(idx)")
    }
  }
}
