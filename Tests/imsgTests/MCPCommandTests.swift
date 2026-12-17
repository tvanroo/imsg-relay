import Commander
import Foundation
import RelayMCP
import RelayReadModel
import Testing

@testable import imsg

@Suite("imsg mcp CLI Command Tests")
struct MCPCommandTests {
  private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("imsg-mcp-cli-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func writeJSON<T: Encodable>(_ value: T, to url: URL) throws {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let data = try encoder.encode(value)
    try data.write(to: url)
  }

  @Test("CommandRouter registers mcp right after relay with expected options")
  func commandRegistrationAndHelp() throws {
    let router = CommandRouter()
    let names = router.specs.map(\.name)
    let relayIndex = try #require(names.firstIndex(of: "relay"))
    let mcpIndex = try #require(names.firstIndex(of: "mcp"))
    #expect(mcpIndex == relayIndex + 1)

    let spec = router.specs[mcpIndex]
    let help = HelpPrinter.renderCommand(rootName: "imsg", spec: spec).joined(separator: "\n")
    #expect(help.contains("--policy-path"))
    #expect(help.contains("--fixture-dir"))
    #expect(help.contains("--catalog-revision"))
    #expect(help.contains("MAC_RELAY_MCP_ASSISTANT_TOKEN"))
  }

  @Test("Catalog 2 requires an explicit opt-in and valid launcher credential")
  func catalogOptIn() throws {
    let spec = try #require(CommandRouter().specs.first { $0.name == "mcp" })
    let parser = CommandParser(signature: spec.signature)
    let token = UUID().uuidString
    let environment = ["MAC_RELAY_MCP_ASSISTANT_TOKEN": token]
    for arguments in [[], ["--catalog-revision", "1"]] {
      let values = try parser.parse(arguments: arguments)
      #expect(try MCPCommand.credential(values: values, environment: environment) == nil)
    }
    let expanded = try parser.parse(arguments: ["--catalog-revision", "2"])
    let credential = try #require(
      try MCPCommand.credential(values: expanded, environment: environment))
    #expect(credential.caller.catalogRevision == .expanded)
    for invalid in [[:], ["MAC_RELAY_MCP_ASSISTANT_TOKEN": token + "-invalid"]] {
      do {
        _ = try MCPCommand.credential(values: expanded, environment: invalid)
        Issue.record("Expected a missing or malformed token to be rejected")
      } catch let error as MCPCommandError {
        #expect(!error.description.contains(token))
      }
    }
    #expect(throws: (any Error).self) {
      let duplicate = try parser.parse(arguments: [
        "--catalog-revision", "1", "--catalog-revision", "2",
      ])
      _ = try MCPCommand.credential(values: duplicate, environment: environment)
    }
    for revision in ["0", "3", "02", "-1", "expanded"] {
      #expect(throws: (any Error).self) {
        let values = try parser.parse(arguments: ["--catalog-revision", revision])
        _ = try MCPCommand.credential(values: values, environment: environment)
      }
    }
  }

  @Test("Standalone fixture launcher advertises the chosen schema without granting new access")
  func standaloneCatalog() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let policy = dir.appendingPathComponent("policy.json")
    let spec = try #require(CommandRouter().specs.first { $0.name == "mcp" })
    for revision in ["1", "2"] {
      let values = try CommandParser(signature: spec.signature).parse(arguments: [
        "--catalog-revision", revision, "--policy-path", policy.path, "--fixture-dir", dir.path,
      ])
      let token = UUID().uuidString
      let input = Pipe()
      let output = dir.appendingPathComponent("output-" + revision)
      try Data().write(to: output)
      let handle = try FileHandle(forWritingTo: output)
      let requests = [
        #"{"jsonrpc":"2.0","id":1,"method":"server/discover"}"#,
        #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
        #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"sources_list"}}"#,
      ]
      try input.fileHandleForWriting.write(
        contentsOf: Data((requests.joined(separator: "\n") + "\n").utf8))
      try input.fileHandleForWriting.close()
      try await MCPCommand.run(
        values: values, runtime: RuntimeOptions(parsedValues: values),
        inputHandle: input.fileHandleForReading, outputHandle: handle,
        environment: ["MAC_RELAY_MCP_ASSISTANT_TOKEN": token]
      )
      try handle.close()
      let text = try String(contentsOf: output, encoding: .utf8)
      #expect(!text.lowercased().contains(token.lowercased()))
      let responses = try text.split(separator: "\n").map { try MCPJSONValue.parse(String($0)) }
      let catalog = try #require(responses.first { $0["id"] == .int(2) })
      let tools = try #require(catalog["result"]?["tools"]?.arrayValue)
      #expect(tools.count == 6)
      let list = try #require(tools.first { $0["name"] == .string("items_list") })
      let options = list["inputSchema"]?["properties"]?["source"]?["enum"]?.arrayValue
      #expect(options?.count == (revision == "2" ? 13 : 6))
      let sources = try #require(responses.first { $0["id"] == .int(3) })
      #expect(sources["result"]?["structuredContent"]?["sources"] == .array([]))
    }
  }

  @Test("MCPCommand serves stdio JSON-RPC against --policy-path and --fixture-dir and exits on EOF")
  func mcpCommandWithFixturesAndPipes() async throws {
    let tempDir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let policyURL = tempDir.appendingPathComponent("mcp-policy.json")
    let policyStore = MCPPolicyStore(fileURL: policyURL)
    try policyStore.setLocalSources([.messages, .notes])

    let fixtureDir = tempDir.appendingPathComponent("fixtures", isDirectory: true)
    try FileManager.default.createDirectory(at: fixtureDir, withIntermediateDirectories: true)

    let baseDate = Date(timeIntervalSince1970: 1_765_740_000)
    let messages = [
      FixtureMessage(
        rowID: 1,
        chatID: 1,
        chatIdentifier: "+15550100101",
        chatName: "Alice",
        sender: "+15550100101",
        text: "Your login code is 814209",
        date: baseDate.addingTimeInterval(20)
      ),
      FixtureMessage(
        rowID: 2,
        chatID: 2,
        chatIdentifier: "+15550100102",
        chatName: "Bob",
        sender: "+15550100102",
        text: "Meeting moved to 3pm",
        date: baseDate.addingTimeInterval(10)
      ),
    ]
    let notes = [
      [
        "noteID": "fixture-note-1",
        "title": "Project Plan",
        "folderName": "Work",
        "snippet": "Phase 1 milestone",
        "bodyText": "Phase 1 milestone details",
        "createdAt": "2026-01-01T00:00:00Z",
        "modifiedAt": "2026-01-01T01:00:00Z",
      ]
    ]
    try writeJSON(messages, to: fixtureDir.appendingPathComponent("messages.json"))
    try writeJSON(notes, to: fixtureDir.appendingPathComponent("notes.json"))

    let spec = try #require(CommandRouter().specs.first { $0.name == "mcp" })
    let values = try CommandParser(signature: spec.signature).parse(arguments: [
      "--policy-path", policyURL.path,
      "--fixture-dir", fixtureDir.path,
    ])
    let runtime = RuntimeOptions(parsedValues: values)

    let inputPipe = Pipe()
    let outputPipe = Pipe()
    let errorPipe = Pipe()

    let response = Task.detached { try outputPipe.fileHandleForReading.readToEnd() ?? Data() }
    let runTask = Task {
      try await MCPCommand.run(
        values: values,
        runtime: runtime,
        inputHandle: inputPipe.fileHandleForReading,
        outputHandle: outputPipe.fileHandleForWriting,
        errorHandle: errorPipe.fileHandleForWriting
      )
    }

    let requests = [
      #"{"jsonrpc":"2.0","id":1,"method":"server/discover"}"#,
      #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
      #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
      #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"sources_list"}}"#,
      #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"items_list","arguments":{"source":"messages"}}}"#,
    ]
    let payload = requests.joined(separator: "\n") + "\n"
    try inputPipe.fileHandleForWriting.write(contentsOf: Data(payload.utf8))
    try inputPipe.fileHandleForWriting.close()

    try await runTask.value
    try outputPipe.fileHandleForWriting.close()
    try errorPipe.fileHandleForWriting.close()

    let outData = try await response.value
    let outText = try #require(String(data: outData, encoding: .utf8))
    let lines = outText.split(separator: "\n").map(String.init)
    try #require(lines.count == 4)

    let discover = try MCPJSONValue.parse(lines[0])
    #expect(discover["result"]?["serverInfo"]?["name"] == .string("Mac Relay"))
    #expect(discover["result"]?["resultType"] == .string("complete"))

    let toolsList = try MCPJSONValue.parse(lines[1])
    #expect(toolsList["result"]?["tools"]?.arrayValue?.count == 6)

    let sourcesCall = try MCPJSONValue.parse(lines[2])
    let approved = try #require(sourcesCall["result"]?["structuredContent"]?["sources"]?.arrayValue)
    #expect(Set(approved.compactMap { $0["source"]?.stringValue }) == ["messages", "notes"])

    let messagesCall = try MCPJSONValue.parse(lines[3])
    let items = try #require(messagesCall["result"]?["structuredContent"]?["items"]?.arrayValue)
    #expect(items.count == 1)
    #expect(items[0]["snippet"] == .string("Meeting moved to 3pm"))
  }

  @Test(
    "imsg mcp subprocess serves JSON-RPC over stdin/stdout with --policy-path and --fixture-dir")
  func mcpSubprocessSmoke() throws {
    let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    let candidates = [
      cwd.appendingPathComponent(".build/out/Products/Debug/imsg"),
      cwd.appendingPathComponent(".build/debug/imsg"),
      cwd.appendingPathComponent(".build/arm64-apple-macosx/debug/imsg"),
      cwd.appendingPathComponent(".build/x86_64-apple-macosx/debug/imsg"),
    ]
    let executable = try #require(
      candidates.first(where: {
        FileManager.default.isExecutableFile(atPath: $0.path)
      })
    )

    let tempDir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let policyURL = tempDir.appendingPathComponent("mcp-policy.json")
    let policyStore = MCPPolicyStore(fileURL: policyURL)
    try policyStore.setLocalSources([.contacts])

    let fixtureDir = tempDir.appendingPathComponent("fixtures", isDirectory: true)
    try FileManager.default.createDirectory(at: fixtureDir, withIntermediateDirectories: true)
    try writeJSON(
      [FixtureContact(identifier: "c-1", fullName: "Grace Hopper", emails: ["grace@example.com"])],
      to: fixtureDir.appendingPathComponent("contacts.json")
    )

    let process = Process()
    process.executableURL = executable
    process.arguments = [
      "mcp",
      "--policy-path", policyURL.path,
      "--fixture-dir", fixtureDir.path,
    ]
    let stdinPipe = Pipe()
    // Discovery can exceed the pipe buffer. Capture both streams without blocking the child.
    let output = tempDir.appendingPathComponent("responses.jsonl")
    let errors = tempDir.appendingPathComponent("stderr.log")
    try Data().write(to: output)
    try Data().write(to: errors)
    let stdoutFile = try FileHandle(forWritingTo: output)
    let stderrFile = try FileHandle(forWritingTo: errors)
    defer {
      try? stdoutFile.close()
      try? stderrFile.close()
    }
    process.standardInput = stdinPipe
    process.standardOutput = stdoutFile
    process.standardError = stderrFile
    try process.run()

    let payload =
      [
        #"{"jsonrpc":"2.0","id":1,"method":"server/discover"}"#,
        #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"items_list","arguments":{"source":"contacts"}}}"#,
      ].joined(separator: "\n") + "\n"
    try stdinPipe.fileHandleForWriting.write(contentsOf: Data(payload.utf8))
    try stdinPipe.fileHandleForWriting.close()

    process.waitUntilExit()
    #expect(process.terminationStatus == 0)

    let outData = try Data(contentsOf: output)
    let errData = try Data(contentsOf: errors)
    #expect(errData.isEmpty)

    let lines = String(decoding: outData, as: UTF8.self).split(separator: "\n").map(String.init)
    try #require(lines.count == 2)
    let second = try MCPJSONValue.parse(lines[1])
    #expect(
      second["result"]?["structuredContent"]?["items"]?.arrayValue?.first?["title"]
        == .string("Grace Hopper"))
  }

  @Test("MCPCommand rejects missing fixture directory and blank option values")
  func mcpCommandRejectsInvalidOptions() async throws {
    let spec = try #require(CommandRouter().specs.first { $0.name == "mcp" })

    let missingDirValues = try CommandParser(signature: spec.signature).parse(arguments: [
      "--fixture-dir", "/nonexistent/imsg-mcp-fixtures-\(UUID().uuidString)",
    ])
    do {
      try await MCPCommand.run(
        values: missingDirValues, runtime: RuntimeOptions(parsedValues: missingDirValues))
      Issue.record("Expected MCPCommandError.invalidFixtureDirectory")
    } catch let error as MCPCommandError {
      #expect(error.description.contains("Fixture directory"))
    }

    let external = try CommandParser(signature: spec.signature).parse(arguments: [
      "--policy-path", "/tmp/mac-relay-offline-\(UUID().uuidString).json",
    ])
    do {
      try await MCPCommand.run(
        values: external, runtime: RuntimeOptions(parsedValues: external),
        inputHandle: .nullDevice, outputHandle: .nullDevice, errorHandle: .nullDevice)
      Issue.record("Expected rejection before any live reader is opened")
    } catch MCPCommandError.customLivePolicy {
      #expect(MCPCommandError.customLivePolicy.description.contains("--fixture-dir"))
    }

    let blankPolicyValues = try CommandParser(signature: spec.signature).parse(arguments: [
      "--policy-path", "   ",
    ])
    do {
      try await MCPCommand.run(
        values: blankPolicyValues, runtime: RuntimeOptions(parsedValues: blankPolicyValues))
      Issue.record("Expected ParsedValuesError.invalidOption")
    } catch ParsedValuesError.invalidOption(let name) {
      #expect(name == "policy-path")
    }
  }
}
