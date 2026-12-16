import Foundation
import RelayCore
import RelayMCP
import RelayReadModel

struct CloudClientStack {
  let client: any CloudBridgeClientProtocol
  let verifier: EntitlementVerifier
  let isMock: Bool
}

extension RelayMCPViewModel {
  var isCloudDeviceBound: Bool {
    cloudState.selectedSlot != nil || cloudState.cachedEntitlementJWT != nil
  }

  var activeEndpointResolution: CloudBridgeEndpointResolution {
    environmentStore.resolveEndpoint(
      for: cloudBridgeEnvironment,
      customOverride: customEndpointURLInput
    )
  }

  var activeManageURL: URL {
    cloudBridgeEnvironment.defaultManageURL
  }

  var activePricingURL: URL {
    cloudBridgeEnvironment.defaultPricingURL
  }

  var activeRecoverURL: URL {
    var comps = URLComponents(url: cloudBridgeEnvironment.defaultManageURL, resolvingAgainstBaseURL: false)
    comps?.path = "/recover"
    return comps?.url ?? URL(string: "https://mac-relay.com/recover")!
  }

  var shouldRunCloudTunnel: Bool {
    guard !isTornDown, !isSystemSleeping else { return false }
    guard cloudBridgeEnvironment.isLive else { return false }
    guard cloudState.cloudBridgeEnabled, cloudState.selectedSlot != nil else { return false }
    guard let deviceID = cloudState.deviceId,
      Self.isLowercaseUUID(deviceID)
    else { return false }
    let entitled =
      verifiedEntitlement?.isEntitled
      ?? (cloudState.entitlementState?.allowsBridgeExecution ?? false)
    guard entitled else { return false }
    return cloudClient is any CloudTunnelNegotiating
  }

  static func makeClientStack(
    environment: CloudBridgeEnvironment,
    customOverride: String,
    environmentStore: CloudBridgeEnvironmentStore,
    identityStore: DeviceIdentityStore,
    mockCloudClient: MockCloudBridgeClient,
    injectedCloudClient: (any CloudBridgeClientProtocol)?,
    injectedEntitlementVerifier: EntitlementVerifier?
  ) -> CloudClientStack {
    if let injectedCloudClient {
      return CloudClientStack(
        client: injectedCloudClient,
        verifier: injectedEntitlementVerifier ?? EntitlementVerifier(pinnedKeysByKID: [:]),
        isMock: injectedCloudClient is MockCloudBridgeClient
      )
    }
    if environment.isLocalPreview {
      let verifier =
        injectedEntitlementVerifier
        ?? EntitlementVerifier(
          pinnedKeysByKID: ["mock-k1": mockCloudClient.issuerPublicKey],
          expectedIssuer: "https://api.mac-relay.com"
        )
      return CloudClientStack(client: mockCloudClient, verifier: verifier, isMock: true)
    }

    let endpoint = environmentStore.resolveEndpoint(
      for: environment,
      customOverride: customOverride
    )
    let portSuffix = endpoint.apiOrigin.port.map { ":\($0)" } ?? ""
    let normalizedIssuer =
      endpoint.apiOrigin.scheme.flatMap { scheme in
        endpoint.apiOrigin.host.map { "\(scheme)://\($0)\(portSuffix)" }
      } ?? endpoint.apiOrigin.absoluteString
    let verifier =
      injectedEntitlementVerifier
      ?? EntitlementVerifier(
        pinnedKeysByKID: environment.pinnedEntitlementPublicKeysByKID,
        expectedIssuer: normalizedIssuer
      )
    let liveClient = LiveCloudBridgeClient(
      baseURL: endpoint.apiOrigin,
      identityStore: identityStore,
      entitlementVerifier: verifier,
      gatewayPublicKey: environment.pinnedGatewayPublicKey,
      allowInsecureLocalTunnelURL: endpoint.allowsInsecureLocalTransport
    )
    return CloudClientStack(client: liveClient, verifier: verifier, isMock: false)
  }

  func selectEnvironment(_ newEnvironment: CloudBridgeEnvironment) async {
    let previous = cloudBridgeEnvironment
    await stopCloudTunnelNow()
    clearAllTransientCloudUIState()

    if newEnvironment != previous && isCloudDeviceBound {
      do {
        cloudState = try identityStore.updateSnapshot { snapshot in
          snapshot.deviceId = nil
          snapshot.selectedSlot = nil
          snapshot.maskedCode = nil
          snapshot.plan = nil
          snapshot.entitlementState = nil
          snapshot.graceEndEpoch = nil
          snapshot.periodEndEpoch = nil
          snapshot.cachedEntitlementJWT = nil
          snapshot.cloudBridgeEnabled = false
          snapshot.serverEpoch = 0
        }
      } catch {
        cloudErrorMessage = error.localizedDescription
        return
      }
    }

    cloudBridgeEnvironment = newEnvironment
    environmentStore.saveEnvironment(newEnvironment)
    rebuildClientStack()
    tunnelState = .disconnected
    isTunnelConnected = false
    cloudStatusMessage = "Switched Cloud Bridge to \(newEnvironment.shortLabel)."
    refreshKeepAwakeConditions()
  }

  func applyCustomEndpointOverride(_ rawValue: String) async {
    switch CloudBridgeEnvironmentStore.validateCustomEndpoint(rawValue) {
    case .failure(let error):
      cloudErrorMessage = error.errorDescription
    case .success(let parsedURL):
      let normalized = parsedURL?.absoluteString ?? ""
      customEndpointURLInput = normalized
      environmentStore.saveCustomEndpointOverride(normalized)
      cloudErrorMessage = nil
      rebuildClientStack()
      if cloudBridgeEnvironment.isLive {
        await reconcileCloudTunnelNow()
      }
      cloudStatusMessage =
        normalized.isEmpty
        ? "Cleared custom endpoint override."
        : "Using custom endpoint \(normalized)."
    }
  }

  func reconcileCloudTunnel() async {
    await enqueueTunnelOperation { [weak self] in
      await self?.reconcileCloudTunnelNow()
    }
  }

  func pushPolicyVersionToTunnel(_ version: Int) async {
    cloudState = identityStore.snapshot()
    guard let tunnel = cloudTunnel else { return }
    await tunnel.updatePolicyVersion(version, sessionEpoch: cloudState.serverEpoch)
  }

  func handleWillSleep() {
    isSystemSleeping = true
    keepAwakeController.handleWillSleep()
    keepAwakeState = keepAwakeController.state
    enqueueTunnelOperationDetached { [weak self] in
      guard let self, let tunnel = self.cloudTunnel else { return }
      await tunnel.handleWillSleep()
      self.refreshKeepAwakeConditions()
    }
  }

  func handleDidWake() {
    isSystemSleeping = false
    keepAwakeController.handleDidWake()
    keepAwakeState = keepAwakeController.state
    refreshKeepAwakeConditions()
    enqueueTunnelOperationDetached { [weak self] in
      guard let self else { return }
      if let tunnel = self.cloudTunnel, self.shouldRunCloudTunnel {
        await tunnel.handleDidWake()
      } else {
        await self.reconcileCloudTunnelNow()
      }
      self.refreshKeepAwakeConditions()
    }
  }

  func teardownKeepAwake() {
    isTornDown = true
    localMCPSocketServer?.stop()
    localMCPSocketServer = nil
    pairingCountdownTask?.cancel()
    pairingCountdownTask = nil
    clearIncomingPairRequest()
    keepAwakeController.teardown()
    keepAwakeState = keepAwakeController.state
    enqueueTunnelOperationDetached { [weak self] in
      await self?.stopCloudTunnelNow()
    }
  }

  func confirmIncomingPairing(approved: Bool) async {
    guard let deviceID = cloudState.deviceId,
      let request = incomingPairRequest,
      !request.requestId.isEmpty
    else { return }
    isCloudBusy = true
    defer { isCloudBusy = false }

    do {
      try await cloudClient.confirmPairing(
        deviceId: deviceID,
        requestId: request.requestId,
        approved: approved
      )
      if approved {
        recordPairingAudit(for: request, fallbackCode: activePairingRequest?.pairCode)
      }
      if activePairingRequest?.requestId.isEmpty == true
        || activePairingRequest?.pairCode == request.pairCode
      {
        clearPairingRequest()
      }
      clearIncomingPairRequest()
      await refreshCloudStatus()
      cloudStatusMessage =
        approved ? "Approved remote client pairing." : "Denied remote client pairing."
      cloudErrorMessage = nil
    } catch CloudBridgeError.pairingNotFound, CloudBridgeError.pairingExpired {
      clearIncomingPairRequest()
      cloudErrorMessage = "Pairing request expired or was no longer valid."
    } catch {
      cloudErrorMessage = error.localizedDescription
    }
  }

  func dismissIncomingPairRequest() {
    clearIncomingPairRequest()
  }

  // MARK: - Internal Tunnel & Pairing Helpers

  func reconcileCloudTunnelNow() async {
    guard shouldRunCloudTunnel else {
      await stopCloudTunnelNow()
      return
    }
    let endpoint = activeEndpointResolution
    if cloudTunnel != nil && activeTunnelEndpointURL == endpoint.apiOrigin {
      await cloudTunnel?.updatePolicyVersion(policy.policyVersion)
      return
    }
    await stopCloudTunnelNow()
    await startCloudTunnelIfNeededNow()
  }

  func stopCloudTunnelNow() async {
    let existing = cloudTunnel
    cloudTunnel = nil
    activeTunnelID = nil
    activeTunnelEndpointURL = nil
    if let existing {
      await existing.stop()
      tunnelState = .stopped
    } else if tunnelState == .connecting || tunnelState == .connected || tunnelState == .sleeping {
      tunnelState = .stopped
    }
    isTunnelConnected = false
    keepAwakeController.setTunnelConnected(false)
    refreshKeepAwakeConditions()
  }

  private func startCloudTunnelIfNeededNow() async {
    guard shouldRunCloudTunnel,
      let deviceID = cloudState.deviceId,
      let negotiator = cloudClient as? any CloudTunnelNegotiating
    else { return }

    let endpoint = activeEndpointResolution
    let service = LiveReadModelService.makeLive(policyStore: policyStore)
    let server = MCPServer(service: service, policyStore: policyStore)
    let config = CloudTunnelConfiguration(
      deviceId: deviceID,
      initialPolicyVersion: policy.policyVersion,
      pinnedGatewayPublicKey: cloudBridgeEnvironment.pinnedGatewayPublicKey,
      allowInsecureLocalWS: endpoint.allowsInsecureLocalTransport
    )
    let tunnelID = UUID()
    do {
      let tunnel = try CloudTunnelClient(
        configuration: config,
        negotiator: negotiator,
        identityStore: identityStore,
        mcpServer: server,
        keepAwakeController: keepAwakeController,
        webSocketFactory: webSocketFactory,
        onPairRequest: { [weak self] request in
          await MainActor.run {
            self?.handleIncomingPairRequest(request)
          }
        },
        onStateChange: { [weak self] nextState in
          await MainActor.run {
            self?.handleTunnelStateChange(nextState, for: tunnelID)
          }
        }
      )
      cloudTunnel = tunnel
      activeTunnelID = tunnelID
      activeTunnelEndpointURL = endpoint.apiOrigin
      await tunnel.start()
    } catch {
      cloudErrorMessage = "Failed to start Cloud Bridge tunnel: \(error.localizedDescription)"
      tunnelState = .disconnected
      isTunnelConnected = false
      refreshKeepAwakeConditions()
    }
  }

  private func handleTunnelStateChange(
    _ newState: CloudTunnelConnectionState,
    for tunnelID: UUID
  ) {
    guard activeTunnelID == tunnelID else { return }
    tunnelState = newState
    isTunnelConnected = (newState == .connected)
    refreshKeepAwakeConditions()
  }

  private func handleIncomingPairRequest(_ request: CloudPairingRequest) {
    incomingPairRequest = request
    startIncomingPairCountdown(until: request.expiresAt)
  }

  private func startIncomingPairCountdown(until expiresAt: Date) {
    incomingPairCountdownTask?.cancel()
    incomingPairSecondsRemaining = max(0, Int(ceil(expiresAt.timeIntervalSinceNow)))
    incomingPairCountdownTask = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(1))
        guard let self, let request = self.incomingPairRequest else { break }
        let remaining = max(0, Int(ceil(request.expiresAt.timeIntervalSinceNow)))
        self.incomingPairSecondsRemaining = remaining
        if remaining == 0 {
          break
        }
      }
    }
  }

  private func clearIncomingPairRequest() {
    incomingPairCountdownTask?.cancel()
    incomingPairCountdownTask = nil
    incomingPairRequest = nil
    incomingPairSecondsRemaining = 0
  }

  private func rebuildClientStack() {
    let stack = Self.makeClientStack(
      environment: cloudBridgeEnvironment,
      customOverride: customEndpointURLInput,
      environmentStore: environmentStore,
      identityStore: identityStore,
      mockCloudClient: mockCloudClient,
      injectedCloudClient: injectedCloudClient,
      injectedEntitlementVerifier: injectedEntitlementVerifier
    )
    cloudClient = stack.client
    entitlementVerifier = stack.verifier
    isUsingMockCloudClient = stack.isMock
  }

  private func clearAllTransientCloudUIState() {
    remoteStatus = nil
    verifiedEntitlement = nil
    slots = []
    grants = []
    clearPairingRequest()
    clearIncomingPairRequest()
    cancelPendingDeepLinkActivation()
    cloudStatusMessage = nil
    cloudErrorMessage = nil
  }

  private func enqueueTunnelOperation(_ operation: @escaping @MainActor () async -> Void) async {
    let previous = tunnelLifecycleTask
    let task = Task { @MainActor in
      _ = await previous?.value
      await operation()
    }
    tunnelLifecycleTask = task
    await task.value
  }

  static func isLowercaseUUID(_ value: String) -> Bool {
    value.count == 36 && UUID(uuidString: value)?.uuidString.lowercased() == value
  }

  private func enqueueTunnelOperationDetached(
    _ operation: @escaping @MainActor () async -> Void
  ) {
    let previous = tunnelLifecycleTask
    let task = Task { @MainActor in
      _ = await previous?.value
      await operation()
    }
    tunnelLifecycleTask = task
  }
}
