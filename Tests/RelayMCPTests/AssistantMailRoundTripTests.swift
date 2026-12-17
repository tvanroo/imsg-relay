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
    process.environment?["MCP_SINGLE_USE_PAIRING"] = "1"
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
    try await connect(tunnel)

    // Redeem synthetic, scope-limited direct grants via the actual HTTP gateway.
    let http = NoRedirectHTTPSession()
    defer { http.close() }

    do {
      let endpoint = baseURL.appendingPathComponent("mcp")
      let pairing = try await bridgeClient.issuePairingCode(
        deviceId: deviceId,
        directAccess: CloudDirectAccess(
          sources: [], preview: false, assistantSend: true, assistantReceive: true), oneTime: true)
      try #require(pairing.oneTime)
      let remote = try await exchange(http, baseURL: baseURL, pairing: pairing)
      try await checkOAuthConsumption(
        http, baseURL: baseURL, client: bridgeClient, deviceID: deviceId, used: pairing)
      let initial = try await remote.call("sources_list")
      try #require(initial["sources"] == .array([]))
      let grants = try await bridgeClient.listGrants(deviceId: deviceId)
      let grant = try #require(grants.first)
      try #require(grant.allowsAssistantSend && grant.allowsAssistantReceive)
      let cloud = MCPAssistantIdentity.remote(deviceID: deviceId, grantID: grant.grantId)
      let route = try await store.enable(
        sender: cloud, senderName: "Remote", recipient: local, recipientName: "Local",
        senderRole: "Plan trips", recipientRole: "Review itineraries")
      let localMCP = localServer(token)
      let stranger = localServer(outsider)
      let incomingID = try await remote.deliver(route: route)
      let inbox = try await call(localMCP, "assistant_inbox")
      let notes = try #require(inbox?["messages"]?.arrayValue)
      try #require(notes.count == 1)
      #expect(inbox?["myRole"] == .string("Review itineraries"))
      #expect(notes[0]["senderRole"] == .string("Plan trips"))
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
        sender: local, senderName: "Local", recipient: cloud, recipientName: "Remote",
        senderRole: "Review itineraries", recipientRole: "Plan trips")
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
      // A reconnect must preserve each independent credential and the pending note.
      await tunnel.handleWillSleep()
      await tunnel.handleDidWake()
      try await connect(tunnel)
      try await remote.receive(replyID)
      #expect(try await store.inbox(for: local).isEmpty)
      try await store.disable(routeID: route.id)
      try await remote.expectDenied("assistant_routes")
      let peers = try await bridgeClient.listGrants(deviceId: deviceId)
      let peer = try #require(
        peers.first { $0.grantId != grant.grantId && $0.allowsAssistantReceive })
      let relay = try await store.enable(
        sender: cloud, senderName: "Remote",
        recipient: .remote(deviceID: deviceId, grantID: peer.grantId),
        recipientName: "Second cloud assistant", senderRole: "Plan trips",
        recipientRole: "Check fares")
      try await remote.verifyCloudRoute(relay, receiver: limited)
      try await store.disable(routeID: relay.id)
      try await limited.expectDenied("assistant_inbox")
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

  private func connect(_ tunnel: CloudTunnelClient) async throws {
    if await tunnel.state == .disconnected { await tunnel.start() }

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
  }

  private func exchange(
    _ http: NoRedirectHTTPSession, baseURL: URL, pairing: CloudPairingRequest
  ) async throws -> Remote {
    let endpoint = baseURL.appendingPathComponent("mcp")
    let code = Remote(http: http, endpoint: endpoint, bearer: pairing.pairCode)
    let invalid = try await code.request("sources_list")
    try #require(invalid.status == 401)
    let url = baseURL.appendingPathComponent("pair/exchange")
    let payload = ["pairCode": pairing.pairCode]
    let exchange = try await http.postJSON(url: url, body: payload)
    try #require(exchange.status == 200)
    let response = try MCPJSONValue.parse(exchange.data)
    let token = try #require(response["access_token"]?.stringValue)
    // Keep the credential itself out of assertion diagnostics.
    let distinct = !token.isEmpty && token != pairing.pairCode
    try #require(distinct)
    #expect(response["token_type"] == .string("Bearer"))
    #expect((response["expires_in"]?.intValue ?? 0) > 0)
    let scope = response["scope"]?.stringValue?.split(separator: " ").map(String.init)
    #expect(Set(scope ?? []) == ["mcp:read", "assistant:send", "assistant:receive"])
    let replay = try await http.postJSON(url: url, body: payload)
    #expect(replay.status == 401)
    let consumed = try await code.request("sources_list")
    #expect(consumed.status == 401)
    return Remote(http: http, endpoint: endpoint, bearer: token)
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

}

extension AssistantMailRoundTripTests {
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
      let data = try #require(json["result"]?["structuredContent"])
      let notice =
        tool == "assistant_routes" || tool == "assistant_inbox"
        ? SourceNotice.text(for: "assistant_notes") : nil
      #expect(data["dataNotice"]?.stringValue == notice)
      return data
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
      #expect(routes["myRole"] == .string("Plan trips"))
      #expect(target["recipientRole"] == .string("Review itineraries"))
      #expect(target["recipientName"] == .string("Local"))
      let payload = [
        "routeID": id, "requestID": UUID().uuidString.lowercased(), "text": "Synthetic draft ready",
      ]
      let sent = try await call("assistant_send", payload)
      let retry = try await call("assistant_send", payload)
      #expect(retry == sent)
      return try #require(sent["messageID"]?.stringValue)
    }

    func verifyCloudRoute(_ route: AssistantMailRoute, receiver: Remote) async throws {
      let routes = try await call("assistant_routes")
      let peers = try #require(routes["routes"]?.arrayValue)
      try #require(peers.count == 1)
      #expect(peers[0]["recipientRole"] == .string("Check fares"))
      #expect(routes["myRole"] == .string("Plan trips"))
      let payload = [
        "routeID": route.id.uuidString.lowercased(), "requestID": UUID().uuidString.lowercased(),
        "text": "Synthetic fare review",
      ]
      let result = try await call("assistant_send", payload)
      let id = try #require(result["messageID"]?.stringValue)
      let inbox = try await receiver.call("assistant_inbox")
      #expect(inbox["myRole"] == .string("Check fares"))
      let messages = try #require(inbox["messages"]?.arrayValue)
      try #require(messages.count == 1)
      #expect(messages[0]["senderRole"] == .string("Plan trips"))
      #expect(messages[0]["text"] == .string("Synthetic fare review"))
      #expect(messages[0]["messageID"] == .string(id))
      try await receiver.expectDenied("assistant_send", payload)
      let ack = try await receiver.call("assistant_ack", ["messageID": id])
      #expect(ack["acknowledged"] == .bool(true))
    }

    func receive(_ id: String) async throws {
      let inbox = try await call("assistant_inbox")
      let messages = try #require(inbox["messages"]?.arrayValue)
      try #require(messages.count == 1)
      #expect(messages[0]["messageID"] == .string(id))
      #expect(inbox["myRole"] == .string("Plan trips"))
      #expect(messages[0]["senderRole"] == .string("Review itineraries"))
      #expect(messages[0]["senderName"] == .string("Local"))
      #expect(messages[0]["text"] == .string("Synthetic review complete"))
      let ack = try await call("assistant_ack", ["messageID": id])
      #expect(ack["acknowledged"] == .bool(true))
      let empty = try await call("assistant_inbox")
      #expect(empty["messages"] == .array([]))
    }
  }
}

extension AssistantMailRoundTripTests {
  /// One code has exactly one consumer, even across OAuth and direct pairing.
  private func checkOAuthConsumption(
    _ http: NoRedirectHTTPSession, baseURL: URL, client: LiveCloudBridgeClient,
    deviceID: String, used: CloudPairingRequest
  ) async throws {
    let spent = try await verifyOAuth(http, baseURL: baseURL, code: used.pairCode)
    #expect(spent == 401)
    let oauth = try await client.issuePairingCode(
      deviceId: deviceID,
      directAccess: CloudDirectAccess(sources: [], preview: false, assistantReceive: true),
      oneTime: true)
    let verified = try await verifyOAuth(http, baseURL: baseURL, code: oauth.pairCode)
    try #require(verified == 200)
    let replay = try await http.postJSON(
      url: baseURL.appendingPathComponent("pair/exchange"), body: ["pairCode": oauth.pairCode])
    #expect(replay.status == 401)
  }

  private func verifyOAuth(_ http: NoRedirectHTTPSession, baseURL: URL, code: String) async throws
    -> Int
  {
    let callbackURI = "https://claude.example.com/e2e/callback"
    let regRes = try await http.postJSON(
      url: baseURL.appendingPathComponent("register"),
      body: [
        "client_name": "Swift E2E Client",
        "redirect_uris": [callbackURI],
        "application_type": "web",
        "token_endpoint_auth_method": "none",
      ]
    )
    try #require(regRes.status == 201)
    let regJSON = try #require(
      try JSONSerialization.jsonObject(with: regRes.data) as? [String: Any]
    )
    let clientId = try #require(regJSON["client_id"] as? String)

    let verifierBytes = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
    let codeVerifier = Base64URLCodec.encode(verifierBytes)
    let sha = SHA256.hash(data: Data(codeVerifier.utf8))
    let codeChallenge = Base64URLCodec.encode(Data(sha))
    let baseURLStr = baseURL.absoluteString
    let mcpResource = "\(baseURLStr)/mcp"

    var authComps = URLComponents(
      url: baseURL.appendingPathComponent("authorize"), resolvingAgainstBaseURL: false
    )!
    authComps.queryItems = [
      URLQueryItem(name: "client_id", value: clientId),
      URLQueryItem(name: "redirect_uri", value: callbackURI),
      URLQueryItem(name: "response_type", value: "code"),
      URLQueryItem(name: "scope", value: "mcp:read assistant:receive"),
      URLQueryItem(name: "state", value: "st_e2e_1"),
      URLQueryItem(name: "code_challenge", value: codeChallenge),
      URLQueryItem(name: "code_challenge_method", value: "S256"),
      URLQueryItem(name: "resource", value: mcpResource),
    ]
    let authGet = try await http.get(url: authComps.url!)
    try #require(authGet.status == 200)
    let cookie1 = try #require(extractHostCookie(from: authGet.headers, name: "__Host-consent"))
    let csrf1 = try #require(extractCSRFToken(from: String(decoding: authGet.data, as: UTF8.self)))

    let verified = try await http.postJSON(
      url: baseURL.appendingPathComponent("authorize/verify"),
      headers: [
        "Cookie": "__Host-consent=\(cookie1)", "X-CSRF-Token": csrf1, "Origin": baseURLStr,
      ], body: ["pairCode": code])
    return verified.status
  }
}
