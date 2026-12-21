import CryptoKit
import Foundation
import RelayReadModel

public actor CloudTunnelClient {
  public static let subprotocol = "json.webpubsub.azure.v1"
  public static let maxWireBytes = 980_000
  public static let defaultHeartbeatInterval: Duration = .seconds(10)
  public static let defaultHeartbeatTimeout: Duration = .seconds(25)
  public static let defaultPresenceTTLSeconds: Int64 = 25
  public static let defaultMaxBackoffSeconds: Double = 60

  private typealias Session = (
    conn: any CloudWebSocketConnection, creds: CloudTunnelCredentials,
    ephem: Curve25519.KeyAgreement.PrivateKey
  )

  private let cfg: CloudTunnelConfiguration
  private let negotiator: any CloudTunnelNegotiating
  private let identityStore: DeviceIdentityStore
  private let mcpServer: MCPServer
  private let keepAwakeController: KeepAwakeController?
  private let webSocketFactory: any CloudWebSocketFactory
  private let replayCache: BridgeReplayCache
  private let onPairRequest: (@Sendable (CloudPairingRequest) async -> Void)?
  private let onStateChange: (@Sendable (CloudTunnelConnectionState) async -> Void)?
  private let now: @Sendable () -> Date

  public private(set) var state: CloudTunnelConnectionState = .disconnected
  public private(set) var lastDisconnectError: String?
  private var mailSession = MCPMailSession()
  private var currentPolicyVersion: Int
  private var currentSessionEpoch: Int = 0
  private var activeSession: Session?
  private var runLoopTask: Task<Void, Never>?
  private var ackCounter: Int64 = 0
  private var lastActivityAt = Date()

  public init(
    configuration: CloudTunnelConfiguration, negotiator: any CloudTunnelNegotiating,
    identityStore: DeviceIdentityStore, mcpServer: MCPServer,
    keepAwakeController: KeepAwakeController? = nil,
    webSocketFactory: any CloudWebSocketFactory = URLSessionCloudWebSocketFactory(),
    replayCache: BridgeReplayCache? = nil,
    onPairRequest: (@Sendable (CloudPairingRequest) async -> Void)? = nil,
    onStateChange: (@Sendable (CloudTunnelConnectionState) async -> Void)? = nil,
    now: @escaping @Sendable () -> Date = Date.init
  ) throws {
    guard LiveCloudBridgeClient.isLowercaseUUID(configuration.deviceId) else {
      throw CloudTunnelError.invalidConfiguration("deviceId must be a lowercase UUID.")
    }
    self.cfg = configuration
    self.currentPolicyVersion = max(0, configuration.initialPolicyVersion)
    self.negotiator = negotiator
    self.identityStore = identityStore
    self.mcpServer = mcpServer
    self.keepAwakeController = keepAwakeController
    self.webSocketFactory = webSocketFactory
    self.replayCache = try replayCache ?? BridgeReplayCache()
    self.onPairRequest = onPairRequest
    self.onStateChange = onStateChange
    self.now = now
  }

  public func start() {
    guard runLoopTask == nil else { return }
    lastDisconnectError = nil
    runLoopTask = Task { [weak self] in await self?.runReconnectLoop() }
  }

  public func stop() async { await teardown(to: .stopped, presence: .closing) }

  public func handleWillSleep() async {
    guard state != .stopped else { return }
    await teardown(to: .sleeping, presence: .sleeping)
  }

  public func handleDidWake() async {
    guard state == .sleeping else { return }
    await transition(to: .disconnected)
    start()
  }

  public func updatePolicyVersion(_ version: Int, sessionEpoch: Int? = nil) async {
    if currentPolicyVersion != max(0, version) || (sessionEpoch ?? 0) > currentSessionEpoch {
      mailSession.invalidate()
      mailSession = MCPMailSession()
    }
    currentPolicyVersion = max(0, version)
    if let sessionEpoch, sessionEpoch > currentSessionEpoch {
      currentSessionEpoch = sessionEpoch
    }
    if let s = activeSession, state == .connected { try? await emitPresence(.awake, on: s) }
  }
}

extension CloudTunnelClient {
  private func teardown(to next: CloudTunnelConnectionState, presence: BridgePresenceStatus) async {
    await transition(to: next)
    let task = runLoopTask
    runLoopTask = nil
    task?.cancel()
    if let s = activeSession {
      activeSession = nil
      try? await emitPresence(presence, on: s)
      s.conn.close(code: .goingAway, reason: nil)
    }
    await setKeepAwake(false)
    await task?.value
  }

  private func runReconnectLoop() async {
    var attempt = 0
    while !Task.isCancelled && state != .stopped && state != .sleeping {
      do {
        await transition(to: .connecting)
        try await runSingleConnection(&attempt)
      } catch is CancellationError {
        break
      } catch {
        lastDisconnectError = error.localizedDescription
        await setKeepAwake(false)
        if state == .stopped || state == .sleeping || Task.isCancelled { break }
        await transition(to: .disconnected)
        let cap = min(
          cfg.maxBackoffSeconds, cfg.minBackoffSeconds * pow(2.0, min(Double(attempt), 10)))
        attempt += 1
        let lo = max(min(cfg.minBackoffSeconds, cap), cap * 0.5)
        try? await Task.sleep(for: .seconds(Double.random(in: lo...cap)))
      }
    }
  }

  private func runSingleConnection(_ attempt: inout Int) async throws {
    let ephem = Curve25519.KeyAgreement.PrivateKey()
    let creds = try await negotiator.negotiateTunnel(
      deviceId: cfg.deviceId, ephemeralPublicKey: ephem.publicKey,
      policyVersion: currentPolicyVersion)
    guard let scheme = creds.wssURL.scheme?.lowercased(),
      scheme == "wss" || (cfg.allowInsecureLocalWS && scheme == "ws")
    else { throw CloudTunnelError.invalidConfiguration("Tunnel URL must use wss://.") }
    let conn = webSocketFactory.makeConnection(url: creds.wssURL, protocols: [Self.subprotocol])
    let session: Session = (conn, creds, ephem)
    currentSessionEpoch = max(currentSessionEpoch, creds.sessionEpoch)
    activeSession = session
    lastActivityAt = now()
    conn.resume()
    defer {
      if activeSession?.conn as AnyObject? === conn as AnyObject? { activeSession = nil }
      conn.close(code: .goingAway, reason: nil)
    }
    for grp in cfg.joinGroups {
      try await sendJSON(["type": "joinGroup", "group": grp, "ackId": nextAck()], over: conn)
    }
    try await emitPresence(.awake, on: session)
    await transition(to: .connected)
    await setKeepAwake(true)
    attempt = 0
    try await withThrowingTaskGroup(of: Void.self) { group in
      group.addTask { [weak self] in try await self?.receiveLoop(session) }
      group.addTask { [weak self] in try await self?.heartbeatLoop(session) }
      _ = try await group.next()
      group.cancelAll()
    }
    await setKeepAwake(false)
  }

  private func receiveLoop(_ s: Session) async throws {
    while !Task.isCancelled && state != .stopped && state != .sleeping {
      let msg = try await s.conn.receive()
      lastActivityAt = now()
      let data: Data
      switch msg {
      case .text(let t): data = Data(t.utf8)
      case .data(let d): data = d
      }
      try await handleInbound(data, on: s)
    }
  }

  private func heartbeatLoop(_ s: Session) async throws {
    while !Task.isCancelled && state == .connected {
      try await Task.sleep(for: cfg.heartbeatInterval)
      guard !Task.isCancelled && state == .connected else { break }
      if Duration.seconds(now().timeIntervalSince(lastActivityAt)) > cfg.heartbeatTimeout {
        throw CloudTunnelError.heartbeatTimedOut
      }
      try await s.conn.sendPing()
      try await emitPresence(.awake, on: s)
    }
  }

  private func handleInbound(_ data: Data, on s: Session) async throws {
    let received = ContinuousClock.now
    guard data.count <= Self.maxWireBytes else {
      throw CloudTunnelError.wireSizeExceeded(data.count)
    }
    guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let type = root["type"] as? String
    else { throw CloudTunnelError.invalidProtocolFrame("Missing Web PubSub 'type'.") }
    if type == "system", root["event"] as? String == "disconnected" {
      throw CloudTunnelError.serverDisconnected(root["message"] as? String)
    }
    guard type == "message" else { return }
    if let seq = (root["sequenceId"] as? NSNumber)?.int64Value {
      try await sendJSON(["type": "sequenceAck", "sequenceId": seq], over: s.conn)
    }
    guard let gwKey = s.creds.gatewayPublicKey ?? cfg.pinnedGatewayPublicKey else {
      throw CloudTunnelError.missingGatewayPublicKey
    }
    do {
      let envData: Data
      if let dict = root["data"] as? [String: Any] {
        envData = try JSONSerialization.data(withJSONObject: dict)
      } else if let str = root["data"] as? String {
        envData = Data(str.utf8)
      } else {
        return
      }
      let env = try BridgeEnvelope.decodeValidated(from: envData)
      guard env.kind == .call || env.kind == .pairRequest else { return }
      let opened = try BridgeEnvelopeCrypto.open(
        envelope: env, verifyingPublicKey: gwKey, recipientPrivateKey: s.ephem,
        nowSeconds: Int64(now().timeIntervalSince1970.rounded(.down)), expectedKind: env.kind,
        expectedDeviceId: cfg.deviceId, minEpoch: Int64(s.creds.sessionEpoch),
        replayCache: replayCache)
      guard case .encrypted(let valid, let pt) = opened else { return }
      if valid.kind == .call {
        await handleCall(valid, plaintext: pt, received: received, on: s)
      } else {
        try await handlePairRequest(valid, plaintext: pt, on: s)
      }
    } catch {}
  }

  private func handleCall(
    _ env: BridgeEnvelope, plaintext: Data, received: ContinuousClock.Instant, on s: Session
  ) async {
    guard let rid = env.rid, let replyGroup = env.replyGroup, isCurrent(env),
      let root = (try? MCPJSONValue.parse(plaintext, rejectDuplicateKeys: true))?.objectValue,
      let keyStr = root["returnKey"]?.stringValue, let keyBytes = Base64URLCodec.decode(keyStr),
      keyBytes.count == 32,
      let returnKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: keyBytes),
      let toolName = root["name"]?.stringValue, !toolName.isEmpty,
      let args = (root["arguments"] ?? .object([:])).objectValue,
      let permissions = CloudCallPermissions.decode(root, deviceID: cfg.deviceId)
    else { return }
    let deadline = received.advanced(by: permissions.budget)
    guard ContinuousClock.now < deadline else { return }
    let caller = permissions.caller
    let server = MCPServer(tunnelParent: mcpServer, permissions: permissions) {
      [mailSession, until = env.until, now] in
      mailSession.isActive && until >= Int64(now().timeIntervalSince1970)
    }
    let rpcReq: MCPJSONValue = .object([
      "jsonrpc": .string("2.0"), "id": .string(rid), "method": .string("tools/call"),
      "params": .object(["name": .string(toolName), "arguments": .object(args)]),
    ])
    let checks = MCPReadBudget.checks ?? MCPAuthorizationChecks()
    await MCPReadBudget.$checks.withValue(checks) {
      await MCPReadBudget.$deadline.withValue(deadline) {
        let check = mcpServer.service.makeReturnCheck(caller: caller)
        let rpcRes = await server.handleMessage(rpcReq)
        guard isCurrent(env), ContinuousClock.now < deadline else { return }
        let pt = buildResultPlaintext(from: rpcRes)
        try? await sealAndSendResult(
          rid: rid, plaintext: pt, returnKey: returnKey, replyGroup: replyGroup, on: s,
          beforeSend: {
            self.mcpServer.policyReloadHandler?()
            try await check()
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline, await self.isCurrent(env) else {
              throw MCPErrorPayload.consentChanged()
            }
          })
      }
    }
  }

  private func isCurrent(_ request: BridgeEnvelope) -> Bool {
    state == .connected && !Task.isCancelled && request.epoch == Int64(currentSessionEpoch)
      && request.policyVersion == Int64(currentPolicyVersion)
      && request.until >= Int64(now().timeIntervalSince1970)
  }

  func sealAndSend(
    rid: String, plaintext: Data, returnKey: Curve25519.KeyAgreement.PublicKey, replyGroup: String
  ) async throws {
    guard let s = activeSession else {
      throw CloudTunnelError.serverDisconnected("No active tunnel session.")
    }
    try await sealAndSendResult(
      rid: rid, plaintext: plaintext, returnKey: returnKey, replyGroup: replyGroup, on: s)
  }

  private func sealAndSendResult(
    rid: String, plaintext: Data, returnKey: Curve25519.KeyAgreement.PublicKey, replyGroup: String,
    on s: Session, beforeSend: @Sendable () async throws -> Void = {}
  ) async throws {
    let key = try identityStore.loadOrCreatePrivateKey()
    let until = Int64(now().timeIntervalSince1970.rounded(.down)) + 30
    let effectiveEpoch = Int64(max(s.creds.sessionEpoch, currentSessionEpoch))
    func sealWire(_ pt: Data) throws -> String {
      let env = try BridgeEnvelopeCrypto.sealEncrypted(
        kind: .result, rid: rid, deviceId: cfg.deviceId, epoch: effectiveEpoch,
        policyVersion: Int64(currentPolicyVersion), until: until, plaintext: pt,
        recipientPublicKey: returnKey, signingPrivateKey: key)
      return try encodeSendToGroup(group: replyGroup, envelope: env)
    }
    if plaintext.count <= BridgeEnvelopeCrypto.maxPlaintextBytes,
      let wire = try? sealWire(plaintext), wire.utf8.count <= Self.maxWireBytes
    {
      try await beforeSend()
      try await s.conn.send(.text(wire))
      return
    }
    let wire = try sealWire(try buildErrorResult(.resultTooLarge))
    guard wire.utf8.count <= Self.maxWireBytes else {
      throw CloudTunnelError.wireSizeExceeded(wire.utf8.count)
    }
    try await beforeSend()
    try await s.conn.send(.text(wire))
  }

  private func handlePairRequest(_ env: BridgeEnvelope, plaintext: Data, on session: Session)
    async throws
  {
    let json = try MCPJSONValue.parse(plaintext, rejectDuplicateKeys: true)
    // The gateway binds its five-minute OAuth consent ticket to this signed envelope.
    guard let root = json.objectValue, let rid = env.rid, root["requestId"]?.stringValue == rid,
      let exp = root["expires"]?.intValue, exp == env.until,
      let cid = root["clientId"]?.stringValue,
      cid.range(of: #"\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z"#, options: .regularExpression) != nil,
      let origin = root["origin"]?.stringValue, Self.isPairingOrigin(origin)
    else { throw CloudTunnelError.invalidCallPayload("Invalid pairing request.") }
    guard let sources = try? CloudGrantConsent.sourceSet(root["sources"] ?? .array([])),
      let scope = CloudAssistantScope(root["scope"])
    else { throw CloudTunnelError.invalidCallPayload("Invalid pairing permissions.") }
    let (grant, content) = try CloudPairingRequest.accessMetadata(root, sources: sources)
    let remaining = exp - Int64(now().timeIntervalSince1970)
    guard (1...300).contains(remaining), isCurrent(env),
      activeSession?.ephem.publicKey.rawRepresentation == session.ephem.publicKey.rawRepresentation
    else { return }
    // Only display consent metadata. Even a legacy frame must never supply a pairing secret.
    await onPairRequest?(
      CloudPairingRequest(
        requestId: rid, pairCode: "", clientId: cid,
        origin: origin, requestedSources: sources, requestsPhotoPreview: scope.preview,
        expiresAt: Date(timeIntervalSince1970: Double(exp)),
        requestsAssistantSend: scope.send, requestsAssistantReceive: scope.receive, grantId: grant,
        requestedContentSources: content, setupReference: root["setupReference"]?.stringValue,
        clientName: root["clientName"]?.stringValue))
  }

  // The gateway checks the native callback path. Only the exact loopback origin
  // reaches this Mac. A port identifies a listener, never an app identity.
  package static func isNativePairingOrigin(_ origin: String) -> Bool {
    let prefix = "http://127.0.0.1:"
    guard origin.utf8.count <= prefix.utf8.count + 5, origin.hasPrefix(prefix),
      let port = UInt16(origin.dropFirst(prefix.count)), port >= 1024
    else { return false }
    return origin.utf8.elementsEqual("\(prefix)\(port)".utf8)
  }

  private static func isPairingOrigin(_ origin: String) -> Bool {
    if isNativePairingOrigin(origin) { return true }
    // Other redirect origins require HTTPS, excluding credentials, paths and query data.
    guard origin.utf8.count <= 512,
      origin.range(
        of: #"\Ahttps://(?:[A-Za-z0-9][A-Za-z0-9.-]*|\[[A-Fa-f0-9:.]+\])(?::[0-9]{1,5})?\z"#,
        options: .regularExpression) != nil,
      let components = URLComponents(string: origin), let host = components.host, !host.isEmpty
    else { return false }
    return (1...65535).contains(components.port ?? 443)
  }

  private func emitPresence(_ status: BridgePresenceStatus, on s: Session) async throws {
    let signingKey = try identityStore.loadOrCreatePrivateKey()
    let until = Int64(now().timeIntervalSince1970.rounded(.down)) + cfg.presenceTTLSeconds
    let effectiveEpoch = Int64(max(s.creds.sessionEpoch, currentSessionEpoch))
    let env = try BridgeEnvelopeCrypto.sealPresence(
      deviceId: cfg.deviceId, epoch: effectiveEpoch,
      policyVersion: Int64(currentPolicyVersion), until: until, status: status,
      ephemeralPublicKey: s.ephem.publicKey, signingPrivateKey: signingKey)
    let wire = try encodeSendToGroup(group: cfg.presenceGroup, envelope: env)
    guard wire.utf8.count <= Self.maxWireBytes else {
      throw CloudTunnelError.wireSizeExceeded(wire.utf8.count)
    }
    try await s.conn.send(.text(wire))
  }

  private func encodeSendToGroup(group: String, envelope: BridgeEnvelope) throws -> String {
    let enc = JSONEncoder()
    enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let envObj = try JSONSerialization.jsonObject(with: try enc.encode(envelope))
    return try encodeFrame([
      "type": "sendToGroup", "group": group, "dataType": "json", "data": envObj, "ackId": nextAck(),
    ])
  }

  private func encodeFrame(_ dict: [String: Any]) throws -> String {
    let data = try JSONSerialization.data(
      withJSONObject: dict, options: [.sortedKeys, .withoutEscapingSlashes])
    guard let text = String(data: data, encoding: .utf8) else {
      throw CloudTunnelError.invalidProtocolFrame("Invalid UTF-8.")
    }
    return text
  }

  private func sendJSON(_ dict: [String: Any], over conn: any CloudWebSocketConnection) async throws
  {
    let text = try encodeFrame(dict)
    guard text.utf8.count <= Self.maxWireBytes else {
      throw CloudTunnelError.wireSizeExceeded(text.utf8.count)
    }
    try await conn.send(.text(text))
  }

  private func buildResultPlaintext(from rpcRes: MCPJSONValue?) -> Data {
    if let r = rpcRes?["result"]?.objectValue {
      let isErr = r["isError"]?.boolValue ?? false
      var out: [String: MCPJSONValue] = [
        "resultType": r["resultType"] ?? .string("complete"),
        "isError": .bool(isErr),
      ]
      if let sc = r["structuredContent"] { out["structuredContent"] = sc }
      if let c = r["content"] {
        out["content"] = c
        if isErr, let txt = c.arrayValue?.first?["text"]?.stringValue,
          let errObj = try? MCPJSONValue.parse(Data(txt.utf8), rejectDuplicateKeys: true)
        {
          out["error"] = errObj
        } else if let img = c.arrayValue?.first(where: { $0["type"]?.stringValue == "image" }),
          let b64 = img["data"]
        {
          // The gateway constructs the single image content block from imageBase64.
          // Duplicating it here would exceed the encrypted frame limit for valid previews.
          out["content"] = nil
          out["imageBase64"] = b64
        }
      }
      // Older gateways require the original closed structured schema. Keep
      // the optional notice alongside it inside the encrypted envelope.
      // The gateway reconstructs text and image blocks after validation.
      if !isErr, var fields = out["structuredContent"]?.objectValue,
        let notice = fields.removeValue(forKey: "dataNotice")
      {
        out["dataNotice"] = notice
        out["structuredContent"] = .object(fields)
        out["content"] = nil
      }
      if let data = try? MCPJSONValue.object(out).serializedData() {
        if out["imageBase64"] == nil && data.count > MCPServer.maxNonMediaResponseBytes {
          return (try? buildErrorResult(.resultTooLarge)) ?? Data("{}".utf8)
        }
        return data
      }
    }
    if let err = rpcRes?["error"], let text = try? (err["data"] ?? err).serializedString(),
      let data = try? wrapErrorText(text)
    {
      return data
    }
    return (try? buildErrorResult(.serviceUnavailable)) ?? Data("{}".utf8)
  }

  private func buildErrorResult(_ code: MCPErrorCode) throws -> Data {
    let p = code == .resultTooLarge ? MCPErrorPayload.resultTooLarge() : .serviceUnavailable()
    let enc = JSONEncoder()
    enc.outputFormatting = [.withoutEscapingSlashes]
    let obj = try? MCPJSONValue.parse(try enc.encode(p), rejectDuplicateKeys: true)
    return try wrapErrorText(String(data: try enc.encode(p), encoding: .utf8) ?? "{}", error: obj)
  }
  private func wrapErrorText(_ text: String, error: MCPJSONValue? = nil) throws -> Data {
    var payload: [String: MCPJSONValue] = [
      "resultType": .string("complete"), "isError": .bool(true),
      "content": .array([.object(["type": .string("text"), "text": .string(text)])]),
    ]
    if let error { payload["error"] = error }
    return try MCPJSONValue.object(payload).serializedData()
  }
  private func nextAck() -> Int64 {
    ackCounter += 1
    return ackCounter
  }
  private func transition(to next: CloudTunnelConnectionState) async {
    guard state != next else { return }
    mailSession.invalidate()
    mailSession = MCPMailSession()
    state = next
    await onStateChange?(next)
  }
  private func setKeepAwake(_ connected: Bool) async {
    guard let keepAwakeController else { return }
    await MainActor.run { keepAwakeController.setTunnelConnected(connected) }
  }
}
