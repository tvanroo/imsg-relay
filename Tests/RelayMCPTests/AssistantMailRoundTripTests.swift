import CryptoKit
import Darwin
import Foundation
import IMsgRelayCore
import RelayCore
import RelayReadModel
import Testing

@testable import RelayMCP

@Suite("Assistant messages across local MCP and the Cloud Bridge tunnel")
struct AssistantMailRoundTripTests {
  @Test(
    "A scoped grant can exchange notes with an identified local assistant, without access to Mac data",
    .enabled(
      if: LocalCloudHarness.override != nil || LocalCloudHarness.available,
      "Set MAC_RELAY_TEST_CLOUD_DIR to the platform cloud directory with npm ci installed."
    ))
  func encryptedRoundTrip() async throws {
    try #require(LocalCloudHarness.available, "Missing local gateway test script or tsx runner")

    let process = Process()
    process.executableURL = LocalCloudHarness.runner
    process.arguments = [LocalCloudHarness.script.path]
    process.currentDirectoryURL = LocalCloudHarness.directory
    process.environment = ProcessInfo.processInfo.environment.filter {
      ["PATH", "TMPDIR", "LANG"].contains($0.key)
    }

    process.environment?["MCP_ASSISTANT_MAIL"] = "1"
    let stdoutPipe = Pipe()
    let stdinPipe = Pipe()
    process.standardOutput = stdoutPipe
    process.standardError = FileHandle.nullDevice
    process.standardInput = stdinPipe

    try process.run()
    defer {
      try? stdinPipe.fileHandleForWriting.close()
      if process.isRunning {
        process.terminate()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while process.isRunning && ContinuousClock.now < deadline { usleep(10_000) }
        if process.isRunning {
          kill(process.processIdentifier, SIGKILL)
          Issue.record("Local gateway did not terminate gracefully")
        }
      }
    }

    let readyLine = try await readReadyLine(
      from: stdoutPipe.fileHandleForReading
    )
    guard let ready = try JSONSerialization.jsonObject(with: readyLine) as? [String: Any],
      let baseURLStr = ready["baseUrl"] as? String,
      let baseURL = URL(string: baseURLStr),
      let codeStr = ready["licenseCode"] as? String,
      let entKid = ready["entitlementKid"] as? String,
      let entPubB64 = ready["entitlementPublicKeyB64"] as? String,
      let gwPubB64 = ready["gatewayPublicKeyB64"] as? String,
      let entPubRaw = Base64URLCodec.decode(entPubB64),
      let gwPubRaw = Base64URLCodec.decode(gwPubB64)
    else {
      Issue.record("The local gateway did not provide a valid readiness message.")
      return
    }

    try #require(baseURL.scheme == "http" && baseURL.host == "127.0.0.1")
    let entPub = try Curve25519.Signing.PublicKey(rawRepresentation: entPubRaw)
    let gwPub = try Curve25519.Signing.PublicKey(rawRepresentation: gwPubRaw)
    let tmpDir = try MCPTestFixtures.makeTempDir()
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    // Activate the synthetic device with the harness license.
    let identityStore = DeviceIdentityStore(
      stateFileURL: tmpDir.appendingPathComponent("cloud-state.json"),
      backend: E2EKeychainBackend()
    )
    let verifier = EntitlementVerifier(
      pinnedKeysByKID: [entKid: entPub],
      expectedIssuer: baseURLStr
    )
    let bridgeClient = LiveCloudBridgeClient(
      baseURL: baseURL,
      proofAudience: baseURLStr,
      identityStore: identityStore,
      entitlementVerifier: verifier,
      gatewayPublicKey: gwPub,
      allowInsecureLocalTunnelURL: true, supportsAssistantMessaging: true
    )

    let deviceId = UUID().uuidString.lowercased()
    let pubKey = try identityStore.publicKey()
    let parsedCode = try CrockfordLicenseCode(parsing: codeStr)
    let activation = try await bridgeClient.activate(
      licenseCode: parsedCode, slot: nil, deviceId: deviceId, publicKey: pubKey
    )
    #expect(activation.slot == 1)

    let env = try MCPTestFixtures.makeFixtureEnvironment(sources: [], previewAllowed: false)
    defer { try? FileManager.default.removeItem(at: env.dir) }
    let store = try AssistantMailStore(directory: tmpDir.appendingPathComponent("mail"))
    let token = UUID().uuidString.lowercased()
    let outsider = UUID().uuidString.lowercased()
    let local = MCPAssistantIdentity.local(token: token)
    let policySnap = try env.policyStore.update {
      $0.localAssistants = ["first": local, "other": .local(token: outsider)]
      try $0.enableIndividualLocalAccess()
    }
    let server = MCPServer(service: env.service, policyStore: env.policyStore, assistantMail: store)
    func localServer(_ key: String) -> MCPServer {
      MCPServer(
        service: env.service, policyStore: env.policyStore,
        caller: .localAssistant(id: key, catalogRevision: .expanded), assistantMail: store)
    }
    let syncedVersion = try await bridgeClient.syncRemotePolicy(
      deviceId: deviceId, policy: policySnap
    )
    #expect(syncedVersion == policySnap.policyVersion)

    // Connect CloudTunnelClient over real WebSocket to Node LocalWebPubSubBroker
    let keepAwake = await MainActor.run {
      KeepAwakeController(powerProvider: E2EPowerProvider(), optedIn: true)
    }
    let tunnelCfg = CloudTunnelConfiguration(
      deviceId: deviceId,
      initialPolicyVersion: syncedVersion,
      heartbeatInterval: .seconds(2),
      heartbeatTimeout: .seconds(25),
      pinnedGatewayPublicKey: gwPub,
      allowInsecureLocalWS: true
    )
    let tunnel = try CloudTunnelClient(
      configuration: tunnelCfg,
      negotiator: bridgeClient,
      identityStore: identityStore,
      mcpServer: server,
      keepAwakeController: keepAwake
    )
    await tunnel.start()

    var connected = false
    for _ in 0..<80 {
      if await tunnel.state == .connected {
        connected = true
        break
      }
      try await Task.sleep(for: .milliseconds(50))
    }
    try #require(connected)
    try await Task.sleep(for: .milliseconds(150))

    // Redeem synthetic, scope-limited direct grants via the actual HTTP gateway.
    let http = NoRedirectHTTPSession()
    defer { http.close() }

    do {
      let endpoint = baseURL.appendingPathComponent("mcp")
      let pairing = try await bridgeClient.issuePairingCode(
        deviceId: deviceId,
        directAccess: CloudDirectAccess(
          sources: [], preview: false, assistantSend: true, assistantReceive: true))
      let remote = Remote(http: http, endpoint: endpoint, bearer: pairing.pairCode)
      let initial = try await remote.call("sources_list")
      try #require(initial["sources"] == .array([]))
      let grants = try await bridgeClient.listGrants(deviceId: deviceId)
      let grant = try #require(grants.first)
      try #require(grant.allowsAssistantSend && grant.allowsAssistantReceive)
      let cloud = MCPAssistantIdentity.remote(deviceID: deviceId, grantID: grant.grantId)
      let route = try await store.enable(
        sender: cloud, senderName: "Remote", recipient: local, recipientName: "Local")
      let localMCP = localServer(token)
      let stranger = localServer(outsider)
      let incomingID = try await remote.deliver(route: route)
      let inbox = try await call(localMCP, "assistant_inbox")
      let notes = try #require(inbox?["messages"]?.arrayValue)
      try #require(notes.count == 1)
      #expect(notes[0]["senderName"] == .string("Remote"))
      #expect(notes[0]["text"] == .string("Synthetic draft ready"))
      #expect(notes[0]["messageID"] == .string(incomingID))
      let ack = ["messageID": MCPJSONValue.string(incomingID)]
      #expect(try await call(stranger, "assistant_inbox") == nil)
      #expect(try await call(stranger, "assistant_ack", ack) == nil)
      #expect(try await call(localMCP, "assistant_ack", ack)?["acknowledged"] == .bool(true))
      #expect(try await call(localMCP, "assistant_routes") == nil)

      // Receiving a note never creates a return path.
      let reverse = try await store.enable(
        sender: local, senderName: "Local", recipient: cloud, recipientName: "Remote")
      let reply: [String: MCPJSONValue] = [
        "routeID": .string(reverse.id.uuidString.lowercased()),
        "requestID": .string(UUID().uuidString.lowercased()),
        "text": .string("Synthetic review complete"),
      ]
      #expect(try await call(stranger, "assistant_send", reply) == nil)
      let sent = try await call(localMCP, "assistant_send", reply)
      let replyID = try #require(sent?["messageID"]?.stringValue)

      // A receive-only grant cannot impersonate the first grant, even with the route ID.
      let other = try await bridgeClient.issuePairingCode(
        deviceId: deviceId,
        directAccess: CloudDirectAccess(sources: [], preview: false, assistantReceive: true))
      let limited = Remote(http: http, endpoint: endpoint, bearer: other.pairCode)
      _ = try await limited.call("sources_list")
      try await limited.expectDenied(
        "assistant_send",
        [
          "routeID": route.id.uuidString.lowercased(), "requestID": UUID().uuidString.lowercased(),
          "text": "Synthetic denied",
        ])
      try await limited.expectDenied("assistant_inbox")
      try await limited.expectDenied("assistant_ack", ["messageID": replyID])
      try await remote.receive(replyID)
      #expect(try await store.inbox(for: local).isEmpty)
      try await store.disable(routeID: route.id)
      try await remote.expectDenied("assistant_routes")
      try await bridgeClient.revokeGrant(deviceId: deviceId, grantId: grant.grantId)
      let revoked = try await remote.request("assistant_inbox")
      #expect(revoked.status == 401)
      _ = try await limited.call("sources_list")
    } catch {
      await tunnel.stop()
      throw error
    }
    await tunnel.stop()
  }

  private func call(_ server: MCPServer, _ name: String, _ args: [String: MCPJSONValue] = [:])
    async throws -> MCPJSONValue?
  {
    let response = try await MCPTestFixtures.callServer(
      server,
      request: [
        "jsonrpc": .string("2.0"), "id": .int(1), "method": .string("tools/call"),
        "params": .object(["name": .string(name), "arguments": .object(args)]),
      ])
    return response["result"]?["structuredContent"]
  }

  private struct Remote {
    let http: NoRedirectHTTPSession
    let endpoint: URL
    let bearer: String

    func request(_ tool: String, _ args: [String: String] = [:]) async throws -> HTTPResult {
      try await callRemoteMCP(
        http: http, mcpURL: endpoint, bearer: bearer, method: "tools/call", toolName: tool,
        arguments: args)
    }

    func call(_ tool: String, _ args: [String: String] = [:]) async throws -> MCPJSONValue {
      let response = try await request(tool, args)
      try #require(response.status == 200)
      let json = try MCPJSONValue.parse(response.data)
      return try #require(json["result"]?["structuredContent"])
    }

    func expectDenied(_ tool: String, _ args: [String: String] = [:]) async throws {
      let response = try await request(tool, args)
      if response.status == 400 && tool == "assistant_send" {
        // Tools outside the caller's grant are hidden at the gateway.
        let error = try MCPJSONValue.parse(response.data)
        #expect(error["error"]?["code"]?.intValue == -32602)
        #expect(error["error"]?["message"] == .string("Unknown tool"))
        return
      }
      try #require(response.status == 200)
      let json = try MCPJSONValue.parse(response.data)
      #expect(json["error"] != nil || json["result"]?["isError"] == .bool(true))
      #expect(json["result"]?["structuredContent"] == nil)
    }

    func deliver(route: AssistantMailRoute) async throws -> String {
      let routes = try await call("assistant_routes")
      let target = try #require(routes["routes"]?.arrayValue?.first)
      let id = try #require(target["routeID"]?.stringValue)
      #expect(id == route.id.uuidString.lowercased())
      #expect(target["recipientName"] == .string("Local"))
      let payload = [
        "routeID": id, "requestID": UUID().uuidString.lowercased(), "text": "Synthetic draft ready",
      ]
      let sent = try await call("assistant_send", payload)
      let retry = try await call("assistant_send", payload)
      #expect(retry == sent)
      return try #require(sent["messageID"]?.stringValue)
    }

    func receive(_ id: String) async throws {
      let inbox = try await call("assistant_inbox")
      let messages = try #require(inbox["messages"]?.arrayValue)
      try #require(messages.count == 1)
      #expect(messages[0]["messageID"] == .string(id))
      #expect(messages[0]["senderName"] == .string("Local"))
      #expect(messages[0]["text"] == .string("Synthetic review complete"))
      let ack = try await call("assistant_ack", ["messageID": id])
      #expect(ack["acknowledged"] == .bool(true))
      let empty = try await call("assistant_inbox")
      #expect(empty["messages"] == .array([]))
    }
  }
}
