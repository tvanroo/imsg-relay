import CryptoKit
import Foundation
import IMsgRelayCore
import RelayCore
import RelayReadModel
import Testing

@testable import RelayMCP

@Suite("Live Swift-to-Node HTTP & WSS End-to-End")
struct LiveNodeIntegrationTests {
  @Test("Swift LiveCloudBridgeClient + CloudTunnelClient + Node Gateway E2E")
  func liveSwiftToNodeRoundTrip() async throws {
    let thisFile = URL(fileURLWithPath: #filePath)
    let imsgRoot = thisFile.deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
    let cloudDir = imsgRoot.deletingLastPathComponent()
      .appendingPathComponent("mac-relay-platform/cloud")
    let harnessPath = cloudDir.appendingPathComponent("test/e2e-harness.ts")
    let tsxPath = cloudDir.appendingPathComponent("node_modules/.bin/tsx")

    guard FileManager.default.fileExists(atPath: harnessPath.path),
      FileManager.default.isExecutableFile(atPath: tsxPath.path)
    else {
      // Standalone imsg-relay checkouts without sibling mac-relay-platform skip cleanly.
      return
    }

    let process = Process()
    process.executableURL = tsxPath
    process.arguments = [harnessPath.path]
    process.currentDirectoryURL = cloudDir

    let stdoutPipe = Pipe()
    let stderrPipe = Pipe()
    let stdinPipe = Pipe()
    process.standardOutput = stdoutPipe
    process.standardError = stderrPipe
    process.standardInput = stdinPipe

    try process.run()
    defer {
      try? stdinPipe.fileHandleForWriting.close()
      if process.isRunning {
        process.terminate()
        process.waitUntilExit()
      }
    }

    let readyLine = try await readReadyLine(
      from: stdoutPipe.fileHandleForReading, process: process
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
      let errData = stderrPipe.fileHandleForReading.availableData
      let errStr = String(data: errData, encoding: .utf8) ?? ""
      Issue.record("e2e-harness failed to emit readiness JSON. stderr: \(errStr)")
      return
    }

    let entPub = try Curve25519.Signing.PublicKey(rawRepresentation: entPubRaw)
    let gwPub = try Curve25519.Signing.PublicKey(rawRepresentation: gwPubRaw)
    let tmpDir = try MCPTestFixtures.makeTempDir()
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    // 1. Bind Mac via LiveCloudBridgeClient + sync the remote subset.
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
      allowInsecureLocalTunnelURL: true
    )

    let deviceId = UUID().uuidString.lowercased()
    let pubKey = try identityStore.publicKey()
    let parsedCode = try CrockfordLicenseCode(parsing: codeStr)
    let activation = try await bridgeClient.activate(
      licenseCode: parsedCode, slot: nil, deviceId: deviceId, publicKey: pubKey
    )
    #expect(activation.slot == 1)

    // 2. Add two synthetic mailboxes to the existing legacy fixtures.
    let env = try MCPTestFixtures.makeFixtureEnvironment(
      sources: Set(MCPSource.allCases),
      previewAllowed: true
    )
    defer { try? FileManager.default.removeItem(at: env.dir) }
    let fixtureDir = env.dir.appendingPathComponent("fixtures")
    let mail = ["approved", "excluded"].map { mailbox in
      FixtureScopedRecord(
        source: .mail, key: "synthetic-key-\(mailbox)", resourceID: mailbox,
        title: "Subject-\(mailbox)",
        payload: .mail(
          from: "Fixture", mailbox: "Inbox", bodyText: "Body-\(mailbox)", bodyAvailable: true))
    }
    try JSONEncoder().encode(mail).write(to: fixtureDir.appendingPathComponent("scoped.json"))
    let service = LiveReadModelService(
      policyStore: env.policyStore, tccChecker: env.tcc,
      tokenCodec: MCPTokenCodec(key: SymmetricKey(size: .bits256)),
      fixtureBackend: try FixtureDirectoryLoader.load(from: fixtureDir))
    let server = MCPServer(service: service, policyStore: env.policyStore)
    let policySnap = try env.policyStore.update {
      $0.remote = [.notes, .messages, .photos, .mail]
      $0.localContentSources = [.mail]
      $0.remoteContentSources = [.mail]
    }
    let syncedVersion = try await bridgeClient.syncRemotePolicy(
      deviceId: deviceId, policy: policySnap
    )
    #expect(syncedVersion == policySnap.policyVersion)

    // 3. Connect CloudTunnelClient over real WebSocket to Node LocalWebPubSubBroker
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
    #expect(connected)
    try await Task.sleep(for: .milliseconds(150))

    // 4. Perform real HTTP OAuth 2.1 DCR + PKCE S256 flow against Node OAuthService
    let http = NoRedirectHTTPSession()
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
    #expect(regRes.status == 201)
    let regJSON = try #require(
      try JSONSerialization.jsonObject(with: regRes.data) as? [String: Any]
    )
    let clientId = try #require(regJSON["client_id"] as? String)

    let verifierBytes = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
    let codeVerifier = Base64URLCodec.encode(verifierBytes)
    let sha = SHA256.hash(data: Data(codeVerifier.utf8))
    let codeChallenge = Base64URLCodec.encode(Data(sha))
    let mcpResource = "\(baseURLStr)/mcp"

    var authComps = URLComponents(
      url: baseURL.appendingPathComponent("authorize"), resolvingAgainstBaseURL: false
    )!
    authComps.queryItems = [
      URLQueryItem(name: "client_id", value: clientId),
      URLQueryItem(name: "redirect_uri", value: callbackURI),
      URLQueryItem(name: "response_type", value: "code"),
      URLQueryItem(name: "scope", value: "mcp:read media:preview"),
      URLQueryItem(name: "state", value: "st_e2e_1"),
      URLQueryItem(name: "code_challenge", value: codeChallenge),
      URLQueryItem(name: "code_challenge_method", value: "S256"),
      URLQueryItem(name: "resource", value: mcpResource),
    ]
    let authGet = try await http.get(url: authComps.url!)
    #expect(authGet.status == 200)
    let cookie1 = try #require(extractHostCookie(from: authGet.headers, name: "__Host-consent"))
    let csrf1 = try #require(extractCSRFToken(from: String(decoding: authGet.data, as: UTF8.self)))

    let verifyRes = try await http.postJSON(
      url: baseURL.appendingPathComponent("authorize/verify"),
      headers: [
        "Cookie": "__Host-consent=\(cookie1)",
        "X-CSRF-Token": csrf1,
        "Origin": baseURLStr,
      ],
      body: ["licenseCode": codeStr]
    )
    #expect(verifyRes.status == 200)
    let cookie2 = extractHostCookie(from: verifyRes.headers, name: "__Host-consent") ?? cookie1
    let verifyJSON = try #require(
      try JSONSerialization.jsonObject(with: verifyRes.data) as? [String: Any]
    )
    let csrf2 = try #require(verifyJSON["csrf"] as? String)

    let approval: [(String, String)] = [
      ("decision", "approve"),
      ("csrf", csrf2),
      ("deviceId", deviceId),
      ("sources", "notes"),
      ("sources", "messages"),
      ("sources", "photos"),
      ("sources", "mail"),
      ("contentSources", "mail"),
      ("preview", "true"),
    ]
    let approvalHeaders = ["Cookie": "__Host-consent=\(cookie2)", "Origin": baseURLStr]
    // An overbroad selection must not issue a code or consume the consent ticket.
    let rejected = try await http.postForm(
      url: baseURL.appendingPathComponent("authorize"),
      headers: approvalHeaders,
      body: formBody(approval + [("sources", "contacts")])
    )
    #expect(rejected.status == 403)
    #expect(rejected.header("Location") == nil)
    let decideRes = try await http.postForm(
      url: baseURL.appendingPathComponent("authorize"),
      headers: approvalHeaders,
      body: formBody(approval)
    )
    #expect(decideRes.status == 303)
    let location = try #require(decideRes.header("Location"))
    let redirComps = try #require(URLComponents(string: location))
    let authCode = try #require(redirComps.queryItems?.first { $0.name == "code" }?.value)

    let tokRes = try await http.postForm(
      url: baseURL.appendingPathComponent("token"),
      headers: [:],
      body: formBody([
        ("grant_type", "authorization_code"),
        ("client_id", clientId),
        ("redirect_uri", callbackURI),
        ("code", authCode),
        ("code_verifier", codeVerifier),
        ("resource", mcpResource),
      ])
    )
    #expect(tokRes.status == 200)
    let tokJSON = try #require(
      try JSONSerialization.jsonObject(with: tokRes.data) as? [String: Any]
    )
    let accessToken = try #require(tokJSON["access_token"] as? String)

    // 5. Execute remote MCP tools over HPKE + WebSocket + Swift MCPServer!
    let notesRes = try await callRemoteMCP(
      http: http, mcpURL: URL(string: mcpResource)!, bearer: accessToken,
      method: "tools/call", toolName: "items_list", arguments: ["source": "notes", "limit": 10]
    )
    #expect(notesRes.status == 200)
    let notesStr = String(decoding: notesRes.data, as: UTF8.self)
    #expect(notesStr.contains("Packing List"))
    #expect(notesStr.contains("\"resultType\":\"complete\""))

    let msgRes = try await callRemoteMCP(
      http: http, mcpURL: URL(string: mcpResource)!, bearer: accessToken,
      method: "tools/call", toolName: "items_list", arguments: ["source": "messages", "limit": 10]
    )
    #expect(msgRes.status == 200)
    let msgStr = String(decoding: msgRes.data, as: UTF8.self)
    #expect(msgStr.contains("Coffee tomorrow"))
    #expect(!msgStr.contains("492817"))

    // Photo list -> scoped photo ID -> photo_preview end-to-end across HPKE!
    let photosList = try await callRemoteMCP(
      http: http, mcpURL: URL(string: mcpResource)!, bearer: accessToken,
      method: "tools/call", toolName: "items_list", arguments: ["source": "photos", "limit": 5]
    )
    #expect(photosList.status == 200)
    let photosJSON = try #require(
      try JSONSerialization.jsonObject(with: photosList.data) as? [String: Any]
    )
    let pRes = try #require(photosJSON["result"] as? [String: Any])
    let pStructured = try #require(pRes["structuredContent"] as? [String: Any])
    let photoItems = try #require(pStructured["items"] as? [[String: Any]])
    let photoId = try #require(photoItems.first?["id"] as? String)

    let previewRes = try await callRemoteMCP(
      http: http, mcpURL: URL(string: mcpResource)!, bearer: accessToken,
      method: "tools/call", toolName: "photo_preview",
      arguments: ["source": "photos", "id": photoId]
    )
    #expect(previewRes.status == 200)
    let previewStr = String(decoding: previewRes.data, as: UTF8.self)
    #expect(previewStr.contains("\"mimeType\":\"image/jpeg\""))
    #expect(previewStr.contains("\"type\":\"image\""))

    // Contacts was NOT remote-approved -> must be denied!
    let contactsRes = try await callRemoteMCP(
      http: http, mcpURL: URL(string: mcpResource)!, bearer: accessToken,
      method: "tools/call", toolName: "items_list", arguments: ["source": "contacts", "limit": 5]
    )
    #expect(contactsRes.status == 200)
    #expect(String(decoding: contactsRes.data, as: UTF8.self).contains("SOURCE_DENIED"))

    // 6. Device approval and local mailbox selection are independently required.
    try await verifyMailGrant(
      bridgeClient: bridgeClient, policyStore: env.policyStore, deviceId: deviceId,
      clientId: clientId, http: http, mcpURL: URL(string: mcpResource)!, bearer: accessToken)

    // 7. Revoke grant -> subsequent /mcp call returns 401
    let revokeRes = try await http.postForm(
      url: baseURL.appendingPathComponent("revoke"),
      headers: [:],
      body: formBody([("client_id", clientId), ("token", accessToken)])
    )
    #expect(revokeRes.status == 200)

    let afterRevoke = try await callRemoteMCP(
      http: http, mcpURL: URL(string: mcpResource)!, bearer: accessToken,
      method: "tools/call", toolName: "items_list", arguments: ["source": "notes", "limit": 5]
    )
    #expect(afterRevoke.status == 401)

    await tunnel.stop()
  }

  private func verifyMailGrant(
    bridgeClient: LiveCloudBridgeClient, policyStore: MCPPolicyStore, deviceId: String,
    clientId: String, http: NoRedirectHTTPSession, mcpURL: URL, bearer: String
  ) async throws {
    let grants = try await bridgeClient.listGrants(deviceId: deviceId)
    let pending = try #require(grants.first { $0.clientId == clientId })
    #expect(pending.pendingApproval && !pending.sources.contains(.mail))
    #expect(pending.requestedContentSources == [.mail])

    func callMail(_ tool: String, id: String? = nil, expectedStatus: Int = 200) async throws
      -> MCPJSONValue
    {
      var arguments: [String: Any] = ["source": "mail"]
      if let id { arguments["id"] = id }
      let response = try await callRemoteMCP(
        http: http, mcpURL: mcpURL, bearer: bearer, method: "tools/call",
        toolName: tool, arguments: arguments)
      #expect(response.status == expectedStatus)
      let text = String(decoding: response.data, as: UTF8.self)
      #expect(!text.contains("excluded"))
      #expect(!text.contains("synthetic-key"))
      return try MCPJSONValue.parse(text)
    }

    // The pending grant still advertises catalog 1. Mail is an invalid argument there.
    let pendingList = try await callMail("items_list", expectedStatus: 400)
    #expect(pendingList["error"]?["code"] == .int(-32602))
    #expect(pendingList["result"] == nil)
    let full = try await bridgeClient.updateGrant(
      deviceId: deviceId, grantId: pending.grantId, grantRevision: pending.grantRevision,
      catalogRevision: 2, sources: pending.requestedSources, contentSources: [.mail])
    let unbound = try await callMail("items_list")
    #expect(unbound["result"]?["isError"] == .bool(true))
    #expect(unbound["result"]?["structuredContent"] == nil)
    let assistant = MCPAssistantIdentity.remote(deviceID: deviceId, grantID: full.grantId)
    try policyStore.setSelections(
      [.mail: MCPResourceSelection(resourceIDs: ["approved"], canReadContent: true)],
      for: assistant, grantRevision: full.grantRevision)

    let listing = try await callMail("items_list")
    let items = try #require(listing["result"]?["structuredContent"]?["items"]?.arrayValue)
    #expect(items.count == 1)
    #expect(items.first?["title"] == .string("Subject-approved"))
    let id = try #require(items.first?["id"]?.stringValue)
    let detail = try await callMail("item_read", id: id)
    let body = detail["result"]?["structuredContent"]?["item"]?["bodyText"]
    #expect(body == .string("Body-approved"))

    let reduced = try await bridgeClient.updateGrant(
      deviceId: deviceId, grantId: full.grantId, grantRevision: full.grantRevision,
      catalogRevision: 2, sources: full.sources, contentSources: [])
    try policyStore.setSelections(
      [.mail: MCPResourceSelection(resourceIDs: ["approved"], canReadContent: false)],
      for: assistant, grantRevision: reduced.grantRevision)
    let denied = try await callMail("item_read", id: id)
    #expect(denied["result"]?["isError"] == .bool(true))
    #expect(try !denied.serializedString().contains("Body-approved"))
    let metadata = try await callMail("items_list")
    #expect(try metadata.serializedString().contains("Subject-approved"))
    #expect(try !metadata.serializedString().contains("Body-approved"))
  }
}

private func readReadyLine(from handle: FileHandle, process: Process) async throws -> Data {
  var readyLine = Data()
  let deadline = Date().addingTimeInterval(15)
  while Date() < deadline {
    let chunk = handle.availableData
    if chunk.isEmpty {
      if !process.isRunning { break }
      try await Task.sleep(for: .milliseconds(25))
      continue
    }
    if let nl = chunk.firstIndex(of: 0x0A) {
      readyLine.append(chunk[..<nl])
      break
    }
    readyLine.append(chunk)
  }
  return readyLine
}

private func callRemoteMCP(
  http: NoRedirectHTTPSession, mcpURL: URL, bearer: String,
  method: String, toolName: String, arguments: [String: Any]
) async throws -> HTTPResult {
  try await http.postJSON(
    url: mcpURL,
    headers: [
      "Authorization": "Bearer \(bearer)",
      "MCP-Protocol-Version": "2026-07-28",
      "Mcp-Method": method,
      "Mcp-Name": toolName,
    ],
    body: [
      "jsonrpc": "2.0",
      "id": 42,
      "method": method,
      "params": [
        "_meta": [
          "io.modelcontextprotocol/protocolVersion": "2026-07-28",
          "io.modelcontextprotocol/clientCapabilities": [:] as [String: Any],
        ],
        "name": toolName,
        "arguments": arguments,
      ],
    ]
  )
}

private func formBody(_ pairs: [(String, String)]) -> Data {
  var comps = URLComponents()
  comps.queryItems = pairs.map { URLQueryItem(name: $0.0, value: $0.1) }
  return Data((comps.percentEncodedQuery ?? "").utf8)
}

private func extractHostCookie(from headers: [String: String], name: String) -> String? {
  guard let raw = headers.first(where: { $0.key.lowercased() == "set-cookie" })?.value else {
    return nil
  }
  for segment in raw.split(separator: ",") {
    let trimmed = segment.trimmingCharacters(in: .whitespaces)
    if let range = trimmed.range(of: "\(name)=") {
      let rest = trimmed[range.upperBound...]
      return rest.split(separator: ";", maxSplits: 1).first.map(String.init)
    }
  }
  return nil
}

private func extractCSRFToken(from html: String) -> String? {
  guard let r1 = html.range(of: "name=\"csrf\""),
    let r2 = html[r1.upperBound...].range(of: "value=\"")
  else { return nil }
  return html[r2.upperBound...].split(separator: "\"", maxSplits: 1).first.map(String.init)
}

private struct HTTPResult {
  let status: Int
  let headers: [String: String]
  let data: Data
  func header(_ name: String) -> String? {
    headers.first { $0.key.lowercased() == name.lowercased() }?.value
  }
}

private final class NoRedirectHTTPSession: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  private lazy var session: URLSession = {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.httpCookieStorage = nil
    cfg.httpShouldSetCookies = false
    return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
  }()

  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }

  func get(url: URL, headers: [String: String] = [:]) async throws -> HTTPResult {
    var req = URLRequest(url: url)
    req.httpMethod = "GET"
    for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
    return try await send(req)
  }

  func postJSON(
    url: URL, headers: [String: String] = [:], body: [String: Any]
  ) async throws -> HTTPResult {
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
    req.httpBody = try JSONSerialization.data(withJSONObject: body)
    return try await send(req)
  }

  func postForm(url: URL, headers: [String: String], body: Data) async throws -> HTTPResult {
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
    req.httpBody = body
    return try await send(req)
  }

  private func send(_ req: URLRequest) async throws -> HTTPResult {
    let (data, res) = try await session.data(for: req)
    let http = res as! HTTPURLResponse
    var hdrs: [String: String] = [:]
    for (k, v) in http.allHeaderFields {
      if let ks = k as? String { hdrs[ks] = "\(v)" }
    }
    return HTTPResult(status: http.statusCode, headers: hdrs, data: data)
  }
}

private final class E2EKeychainBackend: KeychainBackend, @unchecked Sendable {
  private let lock = NSLock()
  private var items: [String: Data] = [:]
  func copyMatching(
    service: String, account: String, returnType: KeychainReturnType
  ) -> (status: Int32, data: Data?) {
    lock.withLock {
      guard let d = items["\(service):\(account)"] else {
        return (KeychainStatus.itemNotFound, nil)
      }
      return (KeychainStatus.success, returnType == .data ? d : nil)
    }
  }
  func add(service: String, account: String, data: Data) -> Int32 {
    update(service: service, account: account, data: data)
  }
  func update(service: String, account: String, data: Data) -> Int32 {
    lock.withLock { items["\(service):\(account)"] = data }
    return KeychainStatus.success
  }
  func delete(service: String, account: String) -> Int32 {
    lock.withLock {
      items.removeValue(forKey: "\(service):\(account)") == nil
        ? KeychainStatus.itemNotFound : KeychainStatus.success
    }
  }
}

private struct E2EPowerProvider: PowerAssertionProviding {
  func isOnACPower() -> Bool { true }
  func acquirePreventUserIdleSystemSleep(reason: String) throws -> UInt32 { 1 }
  func releaseAssertion(id: UInt32) {}
}
