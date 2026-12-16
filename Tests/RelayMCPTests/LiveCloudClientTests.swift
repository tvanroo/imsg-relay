import CryptoKit
import Foundation
import Network
import RelayCore
import RelayReadModel
import Testing

@testable import RelayMCP

private let testDevId = "11111111-2222-4333-8444-555555555555"
private let testLicId = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
private let testReplyGrp = "reply_grp_0123456789abcdef"

private final class MockKeychain: KeychainBackend, @unchecked Sendable {
  private let items = LockBox<[String: Data]>([:])
  func copyMatching(service: String, account: String, returnType: KeychainReturnType) -> (
    status: Int32, data: Data?
  ) {
    guard let d = items.get()["\(service):\(account)"] else {
      return (KeychainStatus.itemNotFound, nil)
    }
    return (KeychainStatus.success, returnType == .data ? d : nil)
  }
  func add(service: String, account: String, data: Data) -> Int32 {
    update(service: service, account: account, data: data)
  }
  func update(service: String, account: String, data: Data) -> Int32 {
    items.update { $0["\(service):\(account)"] = data }
    return KeychainStatus.success
  }
  func delete(service: String, account: String) -> Int32 {
    items.update { $0.removeValue(forKey: "\(service):\(account)") } == nil
      ? KeychainStatus.itemNotFound : KeychainStatus.success
  }
}

private final class MockPower: PowerAssertionProviding, @unchecked Sendable {
  func isOnACPower() -> Bool { true }
  func acquirePreventUserIdleSystemSleep(reason: String) throws -> UInt32 { 1 }
  func releaseAssertion(id: UInt32) {}
}

private actor MockTransport: CloudHTTPTransport {
  private let handler: @Sendable (URLRequest) async throws -> CloudHTTPResponse
  init(_ h: @escaping @Sendable (URLRequest) async throws -> CloudHTTPResponse) { self.handler = h }
  func send(_ r: URLRequest) async throws -> CloudHTTPResponse { try await handler(r) }
}

private actor InMemoryWS: CloudWebSocketConnection {
  private var q: [CloudWebSocketMessage] = []
  private var w: [CheckedContinuation<CloudWebSocketMessage, Error>] = []
  private var closed = false
  private(set) var sent: [String] = []
  nonisolated func resume() {}
  func pushInbound(_ text: String) {
    guard !closed else { return }
    if !w.isEmpty { w.removeFirst().resume(returning: .text(text)) } else { q.append(.text(text)) }
  }
  func send(_ m: CloudWebSocketMessage) async throws {
    guard !closed else { throw URLError(.networkConnectionLost) }
    if case .text(let s) = m { sent.append(s) }
  }
  func receive() async throws -> CloudWebSocketMessage {
    if !q.isEmpty { return q.removeFirst() }
    guard !closed else { throw URLError(.networkConnectionLost) }
    return try await withCheckedThrowingContinuation { w.append($0) }
  }
  func sendPing() async throws { if closed { throw URLError(.timedOut) } }
  nonisolated func close(code: URLSessionWebSocketTask.CloseCode, reason: Data?) {
    Task { await closeAsync() }
  }
  private func closeAsync() {
    guard !closed else { return }
    closed = true
    for x in w { x.resume(throwing: URLError(.cancelled)) }
    w.removeAll()
  }
}

private final class InMemoryWSFactory: CloudWebSocketFactory, @unchecked Sendable {
  private let box: LockBox<[InMemoryWS]>
  let protos = LockBox<[[String]]>([])
  init(_ conns: [InMemoryWS]) { self.box = LockBox(conns) }
  func makeConnection(url: URL, protocols: [String]) -> any CloudWebSocketConnection {
    protos.update { $0.append(protocols) }
    return box.update { $0.isEmpty ? InMemoryWS() : $0.removeFirst() }
  }
}

private final class StaticNegotiator: CloudTunnelNegotiating, @unchecked Sendable {
  private let c: CloudTunnelCredentials
  init(_ c: CloudTunnelCredentials) { self.c = c }
  func negotiateTunnel(
    deviceId: String, ephemeralPublicKey: Curve25519.KeyAgreement.PublicKey, policyVersion: Int
  ) async throws -> CloudTunnelCredentials { c }
}

private final class LocalhostWSServer: @unchecked Sendable {
  private let listener: NWListener
  private let connBox = LockBox<NWConnection?>(nil)
  let msgs = LockBox<[String]>([])
  init() throws {
    let ws = NWProtocolWebSocket.Options()
    ws.autoReplyPing = true
    ws.setSubprotocols([CloudTunnelClient.subprotocol])
    let params = NWParameters.tcp
    params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
    self.listener = try NWListener(using: params, on: .any)
  }
  func start() async throws -> UInt16 {
    try await withCheckedThrowingContinuation { cont in
      let done = LockBox(false)
      listener.stateUpdateHandler = { [weak self] st in
        if case .ready = st, let p = self?.listener.port?.rawValue, done.claim() {
          cont.resume(returning: p)
        } else if case .failed(let e) = st, done.claim() {
          cont.resume(throwing: e)
        }
      }
      listener.newConnectionHandler = { [weak self] conn in
        self?.connBox.update { $0 = conn }
        conn.start(queue: .global())
        self?.readLoop(conn)
      }
      listener.start(queue: .global())
    }
  }
  func sendText(_ t: String) {
    let ctx = NWConnection.ContentContext(
      identifier: "ws", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
    connBox.get()?.send(
      content: Data(t.utf8), contentContext: ctx, isComplete: true, completion: .idempotent)
  }
  func stop() {
    connBox.get()?.cancel()
    listener.cancel()
  }
  private func readLoop(_ c: NWConnection) {
    c.receiveMessage { [weak self] data, _, _, err in
      guard let self, err == nil else { return }
      if let data, let s = String(data: data, encoding: .utf8) { self.msgs.update { $0.append(s) } }
      self.readLoop(c)
    }
  }
}

private final class LockBox<T: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var value: T
  init(_ value: T) { self.value = value }
  func get() -> T { lock.withLock { value } }
  func update<R>(_ body: (inout T) -> R) -> R { lock.withLock { body(&value) } }
}

extension LockBox where T == Bool {
  fileprivate func claim() -> Bool {
    update {
      if $0 { return false }
      $0 = true
      return true
    }
  }
}

func idStore(_ dir: URL, now: @escaping @Sendable () -> Date = Date.init)
  -> DeviceIdentityStore
{
  .init(
    keychainService: "test.cloud", stateFileURL: dir.appendingPathComponent("s.json"),
    backend: MockKeychain(), now: now)
}

private func makeMCPServer(_ dir: URL) throws -> MCPServer {
  let store = MCPPolicyStore(fileURL: dir.appendingPathComponent("mcp-policy.json"))
  try store.setLocalSources([.messages, .notes])
  try store.setRemoteSources([.messages])
  let backend = InMemoryFixtureReadBackend(messages: [
    FixtureMessage(
      rowID: 1, chatID: 1, chatIdentifier: "+15550100102", chatName: "Bob", sender: "+15550100102",
      text: "Coffee tomorrow at 9am?", date: Date(timeIntervalSince1970: 1_765_740_000))
  ])
  let svc = LiveReadModelService(
    policyStore: store, tccChecker: StaticTCCAuthorizationChecker(),
    tokenCodec: .init(key: SymmetricKey(size: .bits256)), fixtureBackend: backend)
  return MCPServer(service: svc, policyStore: store, caller: .local)
}

private func signEnt(
  _ issuer: Curve25519.Signing.PrivateKey, pub: Curve25519.Signing.PublicKey, now: Date,
  st: CloudEntitlementState = .active, epoch: Int = 1
) throws -> String {
  let t = Int64(now.timeIntervalSince1970)
  let c = EntitlementTokenClaims(
    iss: "https://api.mac-relay.com", aud: RelayCorePaths.appBundleIdentifier, sub: testLicId,
    deviceId: testDevId, cnf: .init(jkt: Ed25519JWK(publicKey: pub).jktThumbprint), epoch: epoch,
    plan: .standardMonthly, state: st, iat: t, nbf: t, exp: t + 864_000,
    jti: UUID().uuidString.lowercased())
  return try EntitlementVerifier.sign(claims: c, kid: "ent-k1", privateKey: issuer)
}

private func waitUntil(_ pred: @escaping @Sendable () async -> Bool) async -> Bool {
  let end = Date().addingTimeInterval(3)
  while Date() < end {
    if await pred() { return true }
    try? await Task.sleep(for: .milliseconds(15))
  }
  return await pred()
}

private func sealFrame(
  _ kind: BridgeFrameKind, rid: String, pt: String, to: Curve25519.KeyAgreement.PublicKey,
  by: Curve25519.Signing.PrivateKey, seq: Int? = nil
) throws -> String {
  let env = try BridgeEnvelopeCrypto.sealEncrypted(
    kind: kind, rid: rid, deviceId: testDevId, epoch: seq == nil ? 1 : 2, policyVersion: 1,
    until: Int64(Date().timeIntervalSince1970) + 60, replyGroup: kind == .call ? testReplyGrp : nil,
    plaintext: Data(pt.utf8), recipientPublicKey: to, signingPrivateKey: by)
  var obj: [String: Any] = [
    "type": "message", "from": "group", "dataType": "json",
    "data": try JSONSerialization.jsonObject(with: JSONEncoder().encode(env)),
  ]
  if let seq { obj["sequenceId"] = seq }
  return String(data: try JSONSerialization.data(withJSONObject: obj), encoding: .utf8)!
}

private func openFrame(
  _ wire: String, macPub: Curve25519.Signing.PublicKey,
  hpke: Curve25519.KeyAgreement.PrivateKey? = nil, rid: String? = nil, devId: String? = nil
) throws -> (obj: [String: Any], opened: BridgeOpenedFrame, text: String?) {
  let obj = try #require(try JSONSerialization.jsonObject(with: Data(wire.utf8)) as? [String: Any])
  let env = try BridgeEnvelope.decodeValidated(
    from: JSONSerialization.data(withJSONObject: try #require(obj["data"])))
  let opened = try BridgeEnvelopeCrypto.open(
    envelope: env, verifyingPublicKey: macPub, recipientPrivateKey: hpke, expectedDeviceId: devId,
    expectedRid: rid)
  let text: String? =
    if case .encrypted(_, let pt) = opened { String(data: pt, encoding: .utf8) } else { nil }
  return (obj, opened, text)
}

private func makeTunnel(
  dir: URL, url: String, epoch: Int, gwKey: Curve25519.Signing.PublicKey,
  keepAwake: KeepAwakeController? = nil,
  ws: any CloudWebSocketFactory = URLSessionCloudWebSocketFactory(),
  server: MCPServer? = nil,
  onPair: (@Sendable (CloudPairingRequest) async -> Void)? = nil
) throws -> (tunnel: CloudTunnelClient, macPub: Curve25519.Signing.PublicKey) {
  let store = idStore(dir)
  let creds = CloudTunnelCredentials(
    wssURL: URL(string: url)!, expiresAt: Date().addingTimeInterval(300), replyGroup: testReplyGrp,
    sessionEpoch: epoch, gatewayPublicKey: gwKey)
  let tun = try CloudTunnelClient(
    configuration: .init(
      deviceId: testDevId, joinGroups: ["device.\(testDevId)"],
      heartbeatInterval: .milliseconds(80),
      minBackoffSeconds: 0.05, maxBackoffSeconds: 0.1, allowInsecureLocalWS: true),
    negotiator: StaticNegotiator(creds), identityStore: store,
    mcpServer: try server ?? makeMCPServer(dir),
    keepAwakeController: keepAwake, webSocketFactory: ws, onPairRequest: onPair)
  return (tun, try store.publicKey())
}

private func tempDir(_ tag: String) throws -> URL {
  let d = FileManager.default.temporaryDirectory.appendingPathComponent(
    "mr-\(tag)-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
  return d
}

private func openPresenceHPKE(_ wire: String, macPub: Curve25519.Signing.PublicKey) throws
  -> Curve25519.KeyAgreement.PublicKey
{
  let res = try openFrame(wire, macPub: macPub, devId: testDevId)
  guard case .presence(_, let raw, .awake) = res.opened else {
    throw LiveCloudClientError.invalidResponse("Expected awake presence")
  }
  return try Curve25519.KeyAgreement.PublicKey(rawRepresentation: raw)
}

@Suite("Live Cloud Bridge & Tunnel Clients")
struct LiveCloudClientTests {
  @Test(
    "LiveCloudBridgeClient signs Mac-Proof, verifies JWTs, syncs policy, pairs, negotiates tunnel, and unbinds"
  )
  func liveBridgeLifecycle() async throws {
    let dir = try tempDir("b06")
    defer { try? FileManager.default.removeItem(at: dir) }
    let now = Date(timeIntervalSince1970: 1_770_000_000)
    let store = idStore(dir, now: { now })
    let pub = try store.publicKey()
    let issuer = Curve25519.Signing.PrivateKey()
    let gwKey = Curve25519.Signing.PrivateKey()
    let verifier = EntitlementVerifier(
      pinnedKeysByKID: ["ent-k1": issuer.publicKey], expectedIssuer: "https://api.mac-relay.com")
    let sess = CloudManagementSession(
      cookieValue: "\(testLicId).sec", csrfToken: String(repeating: "c", count: 32),
      siteOrigin: "https://mac-relay.com")
    let transport = MockTransport { req in
      let method = req.httpMethod ?? "GET"
      let path = req.url?.path ?? "/"
      if let proof = req.value(forHTTPHeaderField: "Mac-Proof") {
        let c = try DeviceIdentityStore.verifyMacProof(
          proof, publicKey: pub, expectedAudience: "https://api.mac-relay.com",
          expectedMethod: method, expectedPath: path, expectedBody: req.httpBody ?? Data(),
          now: now)
        #expect(c.sub == (path == "/v1/devices" ? "bind" : testLicId))
      }
      let ok: (Int, String) -> CloudHTTPResponse = { .init(statusCode: $0, body: Data($1.utf8)) }
      let idem = UUID(uuidString: req.value(forHTTPHeaderField: "Idempotency-Key") ?? "") != nil
      switch (method, path) {
      case ("POST", "/v1/devices"):
        #expect(idem)
        let j = try signEnt(issuer, pub: pub, now: now)
        return ok(
          201,
          #"{"licenseId":"\#(testLicId)","deviceId":"\#(testDevId)","slot":1,"#
            + #""entitlement":{"jwt":"\#(j)","refreshAt":1770086400,"state":"active"}}"#)
      case ("POST", "/v1/entitlement"):
        let j = try signEnt(issuer, pub: pub, now: now, st: .grace, epoch: 2)
        return ok(200, #"{"jwt":"\#(j)","refreshAt":1770086400,"state":"grace"}"#)
      case ("PUT", "/v1/policy"):
        #expect(idem)
        return ok(200, #"{"policyVersion":3,"sessionEpoch":4}"#)
      case ("POST", "/v1/pair"): return ok(201, #"{"pairCode":"123456","expires":1770000120}"#)
      case ("POST", "/v1/pair/confirm"): return ok(200, #"{"approved":true}"#)
      case ("POST", "/v1/tunnel"):
        let k = Base64URLCodec.encode(gwKey.publicKey.rawRepresentation)
        return ok(
          200,
          #"{"wss":"wss://pubsub.mac-relay.com/bridge?t=1","expires":1770000300,"#
            + #""replyGroup":"\#(testReplyGrp)","sessionEpoch":4,"connectionNonce":"n1","gatewayPublicKey":"\#(k)"}"#
        )
      case ("DELETE", "/v1/devices/\(testDevId)"):
        #expect(req.value(forHTTPHeaderField: "Origin") == sess.siteOrigin && idem)
        return ok(204, "")
      default: return ok(404, #"{"error":"not_found"}"#)
      }
    }
    let client = LiveCloudBridgeClient(
      identityStore: store, entitlementVerifier: verifier, transport: transport,
      managementSession: sess, now: { now })
    let code = try CrockfordLicenseCode(parsing: "MRLY-ABCD-EFGH-JKMN-PQRS")
    let bound = try await client.activate(
      licenseCode: code, slot: nil, deviceId: testDevId, publicKey: pub)
    #expect(bound.slot == 1 && store.snapshot().selectedSlot == 1)
    let ent = try await client.refreshEntitlement(deviceId: testDevId)
    #expect(ent.status == .grace && ent.epoch == 2)
    let pol = MCPPolicySnapshot(
      policyVersion: 3, local: [.messages, .photos], remote: [.messages], photoPreviewAllowed: true)
    let confirmation = try await client.syncRemotePolicyWithSession(
      deviceId: testDevId, policy: pol)
    #expect(confirmation.version == 3)
    #expect(confirmation.sessionEpoch == 4)
    #expect(store.snapshot().serverEpoch == ent.epoch)
    #expect(try await client.issuePairingCode(deviceId: testDevId).pairCode == "123456")
    try await client.confirmPairing(
      deviceId: testDevId, requestId: "22222222-3333-4444-8555-666666666666", approved: true)
    let ep = Curve25519.KeyAgreement.PrivateKey().publicKey
    let tun = try await client.negotiateTunnel(
      deviceId: testDevId, ephemeralPublicKey: ep, policyVersion: 3)
    #expect(
      tun.replyGroup == testReplyGrp
        && tun.gatewayPublicKey?.rawRepresentation == gwKey.publicKey.rawRepresentation)
    try await client.unbindSlot(deviceId: testDevId, targetDeviceId: testDevId)
    #expect(store.snapshot().selectedSlot == nil)
  }

  @Test("LiveCloudBridgeClient maps HTTP 409/401/410/429 errors")
  func liveBridgeErrors() async throws {
    let dir = try tempDir("err")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = idStore(dir)
    let pub = try store.publicKey()
    let box = LockBox(CloudHTTPResponse(statusCode: 500))
    let client = LiveCloudBridgeClient(
      identityStore: store, entitlementVerifier: EntitlementVerifier(pinnedKeysByKID: [:]),
      transport: MockTransport { _ in box.get() }, initialLicenseId: testLicId)
    let code = try CrockfordLicenseCode(parsing: "MRLY-ABCD-EFGH-JKMN-PQRS")
    func set(_ s: Int, _ b: String = "", _ h: [String: String] = [:]) {
      box.update { $0 = .init(statusCode: s, headers: h, body: Data(b.utf8)) }
    }
    func act() async throws {
      _ = try await client.activate(
        licenseCode: code, slot: nil, deviceId: testDevId, publicKey: pub)
    }
    set(409, #"{"error":"seat_limit"}"#)
    await #expect(throws: CloudBridgeError.seatLimitReached) { try await act() }
    set(401, #"{"error":"invalid_credentials"}"#)
    await #expect(throws: CloudBridgeError.invalidCredentials) { try await act() }
    set(410, #"{"error":"expired"}"#)
    await #expect(throws: CloudBridgeError.pairingExpired) {
      try await client.confirmPairing(
        deviceId: testDevId, requestId: "22222222-3333-4444-8555-666666666666", approved: true)
    }
    set(409, #"{"error":"conflict"}"#)
    let pol = MCPPolicySnapshot(policyVersion: 1, local: [.messages], remote: [.messages])
    await #expect(throws: CloudBridgeError.stalePolicyVersion(expectedGreaterThan: 0, got: 1)) {
      _ = try await client.syncRemotePolicy(deviceId: testDevId, policy: pol)
    }
    set(429, "", ["Retry-After": "12"])
    await #expect(throws: LiveCloudClientError.rateLimited(retryAfterSeconds: 12)) {
      _ = try await client.refreshEntitlement(deviceId: testDevId)
    }
  }

  @Test("CloudTunnelClient runs live URLSessionWebSocketTask + MCPServer + HPKE result round-trip")
  func tunnelLiveWebSocketRoundTrip() async throws {
    let dir = try tempDir("ws")
    defer { try? FileManager.default.removeItem(at: dir) }
    let server = try LocalhostWSServer()
    let port = try await server.start()
    defer { server.stop() }
    let gwSign = Curve25519.Signing.PrivateKey()
    let gwHpke = Curve25519.KeyAgreement.PrivateKey()
    let (tunnel, macPub) = try makeTunnel(
      dir: dir, url: "ws://127.0.0.1:\(port)/bridge", epoch: 2, gwKey: gwSign.publicKey)
    await tunnel.start()

    #expect(await waitUntil { server.msgs.get().contains { $0.contains("\"presence\"") } })
    let macHpke = try openPresenceHPKE(
      try #require(server.msgs.get().first { $0.contains("\"presence\"") }), macPub: macPub)
    let rid = "33333333-4444-4555-8666-777777777777"
    let callPT =
      #"{"grantId":"g1","sources":["messages"],"scope":["mcp:read"],"name":"items_list","#
      + #""arguments":{"source":"messages","limit":5},"returnKey":"\#(Base64URLCodec.encode(gwHpke.publicKey.rawRepresentation))"}"#
    server.sendText(try sealFrame(.call, rid: rid, pt: callPT, to: macHpke, by: gwSign, seq: 7))
    #expect(
      await waitUntil {
        let m = server.msgs.get()
        return m.contains { $0.contains("\"result\"") }
          && m.contains { $0.contains("\"sequenceAck\"") }
      })
    let dec = try openFrame(
      try #require(server.msgs.get().first { $0.contains("\"result\"") }), macPub: macPub,
      hpke: gwHpke, rid: rid)
    #expect(
      dec.obj["group"] as? String == testReplyGrp
        && dec.text?.contains("Coffee tomorrow at 9am?") == true)
    await tunnel.stop()
  }

  @Test(
    "CloudTunnelClient enforces replay, wrong signer, pair_request, KeepAwake sleep/wake, and 980k wire guard"
  )
  @MainActor
  func tunnelSecurityAndLifecycle() async throws {
    let dir = try tempDir("sec")
    defer { try? FileManager.default.removeItem(at: dir) }
    let gwSign = Curve25519.Signing.PrivateKey()
    let wrongSign = Curve25519.Signing.PrivateKey()
    let gwHpke = Curve25519.KeyAgreement.PrivateKey()
    let keepAwake = KeepAwakeController(powerProvider: MockPower(), optedIn: true)
    keepAwake.updateConditions(isEntitled: true, permissionsHealthy: true)
    let conn1 = InMemoryWS()
    let wsFactory = InMemoryWSFactory([conn1, InMemoryWS()])
    let pairs = LockBox<[CloudPairingRequest]>([])
    let (tunnel, macPub) = try makeTunnel(
      dir: dir, url: "wss://pubsub.mac-relay.com/bridge?t=1", epoch: 1, gwKey: gwSign.publicKey,
      keepAwake: keepAwake, ws: wsFactory, onPair: { req in pairs.update { $0.append(req) } })
    let awake: @Sendable () async -> Bool = {
      await MainActor.run { keepAwake.state.isTunnelConnected && keepAwake.isAssertionActive }
    }
    await tunnel.start()
    #expect(await waitUntil { await awake() })
    #expect(wsFactory.protos.get().first == [CloudTunnelClient.subprotocol])
    let pWire = try #require(await conn1.sent.first { $0.contains("\"presence\"") })
    let macHpke = try openPresenceHPKE(pWire, macPub: macPub)
    let retB64 = Base64URLCodec.encode(gwHpke.publicKey.rawRepresentation)
    await conn1.pushInbound(
      try sealFrame(
        .call, rid: "44444444-4444-4444-8444-444444444444",
        pt: #"{"name":"sources_list","returnKey":"\#(retB64)"}"#, to: macHpke, by: wrongSign))
    let pairRid = "55555555-5555-4555-8555-555555555555"
    let pairPT =
      #"{"requestId":"\#(pairRid)","clientId":"c1","origin":"https://claude.ai","#
      + #""scope":["mcp:read","media:preview"],"sources":["messages"],"expires":1770000300}"#
    let pairWire = try sealFrame(.pairRequest, rid: pairRid, pt: pairPT, to: macHpke, by: gwSign)
    await conn1.pushInbound(pairWire)
    #expect(await waitUntil { !pairs.get().isEmpty })
    await conn1.pushInbound(pairWire)
    try await Task.sleep(for: .milliseconds(50))
    #expect(pairs.get().count == 1)
    let hugeRid = "66666666-6666-4666-8666-666666666666"
    try await tunnel.sealAndSend(
      rid: hugeRid,
      plaintext: Data(repeating: 0x41, count: BridgeEnvelopeCrypto.maxPlaintextBytes + 100),
      returnKey: gwHpke.publicKey, replyGroup: testReplyGrp)
    let sent = await conn1.sent
    #expect(sent.allSatisfy { $0.utf8.count <= CloudTunnelClient.maxWireBytes })
    let r = try #require(sent.first { $0.contains("\"result\"") })
    let txt = try openFrame(r, macPub: macPub, hpke: gwHpke, rid: hugeRid).text
    #expect(txt?.contains("RESULT_TOO_LARGE") == true)
    await tunnel.handleWillSleep()
    let slp = await conn1.sent
    #expect(!keepAwake.state.isTunnelConnected && slp.contains { $0.contains("\"sleeping\"") })
    await tunnel.handleDidWake()
    #expect(await waitUntil { await awake() })
    await tunnel.stop()
    #expect(!keepAwake.state.isTunnelConnected)
  }
}

extension LiveCloudClientTests {
  @Test("HPKE expanded grant restricts text and structured output to the active revision")
  func expandedHPKEGrant() async throws {
    let dir = try tempDir("expanded")
    defer { try? FileManager.default.removeItem(at: dir) }
    let signer = Curve25519.Signing.PrivateKey()
    let recipient = Curve25519.KeyAgreement.PrivateKey()
    let conn = InMemoryWS()
    let (tunnel, publicKey) = try makeTunnel(
      dir: dir, url: "wss://example.invalid/tunnel", epoch: 1, gwKey: signer.publicKey,
      ws: InMemoryWSFactory([conn]), server: MCPServer(service: SyntheticCatalogReader()))
    await tunnel.start()
    #expect(await waitUntil { await tunnel.state == .connected })
    let presence = try #require(await conn.sent.first { $0.contains("\"presence\"") })
    let key = try openPresenceHPKE(presence, macPub: publicKey)
    let reply = Base64URLCodec.encode(recipient.publicKey.rawRepresentation)
    for i in 0...2 {
      let rid = UUID().uuidString.lowercased()
      let payload: MCPJSONValue = .object([
        "grantId": .string(testLicId), "catalogRevision": .int(2),
        "grantRevision": .int(i == 0 ? 0 : 1),
        "sources": .array([.string("mail")]),
        "contentSources": .array(i == 1 ? [] : [.string("mail")]),
        "timeoutMs": .int(900), "scope": .string("mcp:read"), "name": .string("item_read"),
        "arguments": .object([
          "source": .string("mail"), "id": .string("opaque_12345678901234567890"),
        ]),
        "returnKey": .string(reply),
      ])
      await conn.pushInbound(
        try sealFrame(.call, rid: rid, pt: payload.serializedString(), to: key, by: signer))
      if i == 0 { continue }
      #expect(await waitUntil { await conn.sent.contains { $0.contains(rid) } })
      let wire = try #require(await conn.sent.first { $0.contains(rid) })
      let result = try openFrame(wire, macPub: publicKey, hpke: recipient, rid: rid)
      let plaintext = try #require(result.text)
      let output = try MCPJSONValue.parse(plaintext)
      #expect(output["isError"] == .bool(i == 1))
      #expect(plaintext.contains("private-marker") == (i == 2))
      #expect((output["structuredContent"] != nil) == (i == 2))
      #expect(plaintext.utf8.count <= 131072)
    }
    #expect(await conn.sent.filter { $0.contains("\"result\"") }.count == 2)
    await tunnel.stop()
  }
}
