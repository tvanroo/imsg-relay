import CryptoKit
import Darwin
import Foundation
import IMsgRelayCore
import RelayCore
import RelayReadModel
import Testing

@testable import RelayMCP

@Suite("Live Swift-to-Node HTTP & WSS End-to-End")
struct LiveNodeIntegrationTests {
  @Test(
    "Swift LiveCloudBridgeClient + CloudTunnelClient + Node Gateway E2E",
    .enabled(
      if: LocalCloudHarness.override != nil || LocalCloudHarness.available,
      "Set MAC_RELAY_TEST_CLOUD_DIR to the platform cloud directory with npm ci installed."
    ), arguments: [false, true])
  func liveSwiftToNodeRoundTrip(usePairCode: Bool) async throws {
    try await runRoundTrip(usePairCode: usePairCode, originalsOnly: false)
  }

  @Test(
    "All six original sources over independent OAuth and direct grants",
    .enabled(
      if: LocalCloudHarness.override != nil || LocalCloudHarness.available,
      "Set MAC_RELAY_TEST_CLOUD_DIR to the platform cloud directory with npm ci installed."
    ))
  func liveSwiftToNodeRoundTripOriginalSources() async throws {
    try await runRoundTrip(usePairCode: false, originalsOnly: true)
  }

  func runRoundTrip(usePairCode: Bool, originalsOnly: Bool, trial: Bool = false)
    async throws
  {
    try #require(LocalCloudHarness.available, "Missing local gateway test script or tsx runner")

    let process = Process()
    process.executableURL = LocalCloudHarness.runner
    process.arguments = [LocalCloudHarness.script.path]
    process.currentDirectoryURL = LocalCloudHarness.directory
    process.environment = ProcessInfo.processInfo.environment.filter {
      ["PATH", "TMPDIR", "LANG"].contains($0.key)
    }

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
    if trial {
      let result = try await bridgeClient.startTrial(deviceId: deviceId, publicKey: pubKey)
      let end = try #require(result.trialExpiresAt)
      #expect(end > Date() && end.timeIntervalSinceNow <= 5401)
      #expect(
        identityStore.reloadSnapshot().trialExpiresAtEpoch == Int64(end.timeIntervalSince1970))
      let oldSession = LiveCloudBridgeClient(
        baseURL: baseURL, proofAudience: baseURLStr, identityStore: identityStore,
        entitlementVerifier: verifier, initialLicenseId: result.licenseId)
      let prior = try await oldSession.fetchStatus(deviceId: deviceId)
      #expect(prior.devices.contains { $0.deviceId == deviceId })
      try await bridgeClient.unbindSlot(deviceId: deviceId, targetDeviceId: deviceId)
      #expect(identityStore.reloadSnapshot().selectedSlot == nil)
      do {
        _ = try await oldSession.fetchStatus(deviceId: deviceId)
        Issue.record("The server still accepted the disconnected trial Mac.")
      } catch CloudBridgeError.invalidCredentials {}
      return
    }
    let parsedCode = try CrockfordLicenseCode(parsing: codeStr)
    let activation = try await bridgeClient.activate(
      licenseCode: parsedCode, slot: nil, deviceId: deviceId, publicKey: pubKey
    )
    #expect(activation.slot == 1)

    // 2. Each new source has one allowed and one excluded resource.
    let env = try MCPTestFixtures.makeFixtureEnvironment(
      sources: Set(MCPSource.allCases), previewAllowed: true)
    defer { try? FileManager.default.removeItem(at: env.dir) }
    let fixtureDir = env.dir.appendingPathComponent("fixtures")
    let fixtures = CloudScopeFixtures()
    try fixtures.write(to: fixtureDir)
    let expanded = CloudScopeFixtures.sources
    try #require(expanded.count == 7)
    let backend = try FixtureDirectoryLoader.load(from: fixtureDir)
    let codec = MCPTokenCodec(key: SymmetricKey(size: .bits256))
    let service: LiveReadModelService
    if originalsOnly {
      service = LiveReadModelService(
        policyStore: env.policyStore, tccChecker: env.tcc, tokenCodec: codec,
        messages: backend, photos: backend, notes: backend, voiceMemos: backend, contacts: backend,
        immich: CloudFixtureImmich(
          jpeg: try MCPTestFixtures.makeSyntheticJPEGData(width: 24, height: 32, warm: true)))
    } else {
      service = LiveReadModelService(
        policyStore: env.policyStore, tccChecker: env.tcc, tokenCodec: codec,
        fixtureBackend: backend)
    }
    let server = MCPServer(service: service, policyStore: env.policyStore)
    let policySnap = try env.policyStore.update {
      if originalsOnly {
        $0.remote = Set(MCPCatalogRevision.legacy.sources)
        return
      }
      $0.remote = expanded.union([.notes, .messages, .photos])
      $0.folderBookmarks = [
        fixtures.oauthResource: Data("oauth".utf8), fixtures.directResource: Data("direct".utf8),
      ]
      $0.localContentSources = expanded
      $0.remoteContentSources = expanded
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
    let pairingInbox = PendingTestPair()
    let tunnel = try CloudTunnelClient(
      configuration: tunnelCfg,
      negotiator: bridgeClient,
      identityStore: identityStore,
      mcpServer: server,
      keepAwakeController: keepAwake, onPairRequest: { await pairingInbox.receive($0) }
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
    defer { http.close() }
    let (clientId, accessToken) = try await authorize(
      http: http, baseURL: baseURL, bridgeClient: bridgeClient, deviceId: deviceId,
      codeStr: codeStr, pairingInbox: usePairCode ? pairingInbox : nil,
      expanded: usePairCode || originalsOnly ? [] : expanded, originalsOnly: originalsOnly)
    let mcpResource = "\(baseURLStr)/mcp"
    if originalsOnly {
      let endpoint = try #require(URL(string: mcpResource))
      let probe = CloudOriginalSourceProbe(
        client: bridgeClient, deviceId: deviceId, http: http, mcpURL: endpoint,
        accessToken: accessToken, scopedPairing: usePairCode)
      try await probe.verify(clientId: clientId)
      await tunnel.stop()
      return
    }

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

    // 6. Both routes require their own signed approval and local selection.
    let url = try #require(URL(string: mcpResource))
    let oauthGrants = try await bridgeClient.listGrants(deviceId: deviceId)
    let oauth = try #require(oauthGrants.first { $0.clientId == clientId })
    try #require(oauth.pendingApproval == !usePairCode)
    let pairing = try await bridgeClient.issuePairingCode(deviceId: deviceId)
    let directBearer = pairing.pairCode
    let first = try await callRemoteMCP(
      http: http, mcpURL: url, bearer: directBearer, method: "tools/call",
      toolName: "sources_list", arguments: [:])
    try #require(first.status == 200)
    let allGrants = try await bridgeClient.listGrants(deviceId: deviceId)
    let direct = try #require(allGrants.first { $0.clientId != clientId && $0.pendingApproval })
    try #require(direct.pendingApproval)
    let oauthProbe = CloudGrantProbe(
      client: bridgeClient, policyStore: env.policyStore, deviceId: deviceId, http: http,
      mcpURL: url, bearer: accessToken, fixtures: fixtures, side: .oauth)
    let directProbe = CloudGrantProbe(
      client: bridgeClient, policyStore: env.policyStore, deviceId: deviceId, http: http,
      mcpURL: url, bearer: directBearer, fixtures: fixtures, side: .direct)
    let approvedOAuth = try await oauthProbe.approve(oauth)
    let approvedDirect = try await directProbe.approve(direct)

    // Keep both grants live throughout the swap. Stale handles could otherwise
    // produce false positives even if grant isolation were broken.
    let oauthIDs = try await oauthProbe.verifyFull()
    let directIDs = try await directProbe.verifyFull()
    try await oauthProbe.reject(directIDs)
    try await directProbe.reject(oauthIDs)
    try await oauthProbe.verifyReads(oauthIDs)
    try await directProbe.verifyReads(directIDs)
    try await oauthProbe.narrowAndRestore(approvedOAuth, ids: oauthIDs)
    try await directProbe.narrowAndRestore(approvedDirect, ids: directIDs)

    // Revoking the direct connection must leave the OAuth grant usable.
    try await bridgeClient.revokeGrant(deviceId: deviceId, grantId: direct.grantId)
    let revoked = try await callRemoteMCP(
      http: http, mcpURL: url, bearer: directBearer, method: "tools/call",
      toolName: "sources_list", arguments: [:])
    #expect(revoked.status == 401)
    let sibling = try await callRemoteMCP(
      http: http, mcpURL: url, bearer: accessToken, method: "tools/call",
      toolName: "items_list", arguments: ["source": "mail"])
    #expect(sibling.status == 200)
    #expect(String(decoding: sibling.data, as: UTF8.self).contains("visible-mail"))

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
}

extension LiveNodeIntegrationTests {
  private func authorize(
    http: NoRedirectHTTPSession, baseURL: URL, bridgeClient: LiveCloudBridgeClient,
    deviceId: String, codeStr: String, pairingInbox: PendingTestPair?, expanded: Set<MCPSource>,
    originalsOnly: Bool
  ) async throws -> (String, String) {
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
    let baseURLStr = baseURL.absoluteString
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

    let verification: [String: String]
    if pairingInbox != nil {
      let request =
        if originalsOnly {
          try await bridgeClient.issuePairingCode(
            deviceId: deviceId, directAccess: CloudDirectAccess(sources: [], preview: false))
        } else {
          try await bridgeClient.issuePairingCode(deviceId: deviceId)
        }
      verification = ["pairCode": request.pairCode]
    } else {
      verification = ["licenseCode": codeStr]
    }
    let verifyRes = try await http.postJSON(
      url: baseURL.appendingPathComponent("authorize/verify"),
      headers: [
        "Cookie": "__Host-consent=\(cookie1)",
        "X-CSRF-Token": csrf1,
        "Origin": baseURLStr,
      ],
      body: verification
    )
    #expect(verifyRes.status == 200)
    let cookie2 = extractHostCookie(from: verifyRes.headers, name: "__Host-consent") ?? cookie1
    let verifyJSON = try #require(
      try JSONSerialization.jsonObject(with: verifyRes.data) as? [String: Any]
    )
    let csrf2 = try #require(verifyJSON["csrf"] as? String)

    let approval: [(String, String)] =
      [
        ("decision", "approve"),
        ("csrf", csrf2),
        ("deviceId", deviceId),
        ("sources", "notes"),
        ("sources", "messages"),
        ("sources", "photos"),
        ("preview", "true"),
      ] + expanded.flatMap { [("sources", $0.rawValue), ("contentSources", $0.rawValue)] }
    let requested =
      originalsOnly
      ? approval + [("sources", "contacts"), ("sources", "voice_memos"), ("sources", "immich")]
      : approval
    let approvalHeaders = ["Cookie": "__Host-consent=\(cookie2)", "Origin": baseURLStr]
    if let pairingInbox {
      let pending = try await pairingInbox.waitForRequest()
      try #require(pending.clientId == clientId)
      #expect(pending.requestedSources.isEmpty)
      #expect(pending.pairCode.isEmpty)
      let beforeConfirmation = try await bridgeClient.fetchStatus(deviceId: deviceId)
      let unconfirmed = try await http.postForm(
        url: baseURL.appendingPathComponent("authorize"),
        headers: approvalHeaders, body: formBody(requested))
      try #require(unconfirmed.status == 403)
      #expect(unconfirmed.header("Location") == nil)
      try await bridgeClient.confirmPairing(
        deviceId: deviceId, requestId: pending.requestId, approved: true)
      let afterConfirmation = try await bridgeClient.fetchStatus(deviceId: deviceId)
      let accessUnchanged = beforeConfirmation.grants == afterConfirmation.grants
      #expect(accessUnchanged)
    }
    // An overbroad selection must not issue a code or consume the consent ticket.
    let rejected = try await http.postForm(
      url: baseURL.appendingPathComponent("authorize"),
      headers: approvalHeaders,
      body: formBody(requested + [("sources", originalsOnly ? "mail" : "contacts")])
    )
    #expect(rejected.status == 403)
    #expect(rejected.header("Location") == nil)
    let decideRes = try await http.postForm(
      url: baseURL.appendingPathComponent("authorize"),
      headers: approvalHeaders,
      body: formBody(requested)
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

    return (clientId, accessToken)
  }
}

extension LiveNodeIntegrationTests {
  @Test(
    "A trial Mac can disconnect early and its former device proof stops working",
    .enabled(
      if: LocalCloudHarness.override != nil || LocalCloudHarness.available,
      "Set MAC_RELAY_TEST_CLOUD_DIR to the platform cloud directory with npm ci installed."
    ))
  func trialDisconnectRoundTrip() async throws {
    try await runRoundTrip(usePairCode: false, originalsOnly: false, trial: true)
  }
}
