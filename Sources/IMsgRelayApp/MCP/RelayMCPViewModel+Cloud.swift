import Foundation
import RelayCore
import RelayMCP
import RelayReadModel

// MARK: - Cloud Bridge, Deep Links & Keep-Awake

extension RelayMCPViewModel {
  func handleIncomingURL(_ url: URL) {
    switch CloudDeepLinkParser.parse(url) {
    case .success(let ticket):
      pendingDeepLinkTicket = ticket
      pendingDeepLinkURL = url
      pendingDeepLinkActivation = PendingDeepLinkActivation(ticket: ticket, url: url)
      cloudErrorMessage = nil
    case .failure(let error):
      pendingDeepLinkTicket = nil
      pendingDeepLinkURL = nil
      pendingDeepLinkActivation = nil
      cloudErrorMessage = error.localizedDescription
    }
  }

  func cancelPendingDeepLinkActivation() {
    pendingDeepLinkTicket = nil
    pendingDeepLinkURL = nil
    pendingDeepLinkActivation = nil
  }

  func confirmPendingDeepLinkActivation(slot: Int? = nil) async {
    guard let ticket = pendingDeepLinkTicket else { return }
    isCloudBusy = true
    defer { isCloudBusy = false }

    do {
      let deviceID = try resolvedOrCreatedDeviceID()
      let publicKey = try identityStore.publicKey()
      let result = try await cloudClient.activate(
        ticket: ticket,
        slot: slot ?? selectedActivationSlot,
        deviceId: deviceID,
        publicKey: publicKey
      )
      try applyActivationResult(result)
      cancelPendingDeepLinkActivation()
      await reconcileCloudTunnel()
      cloudStatusMessage = "Activated Mac in Slot \(result.slot)."
      cloudErrorMessage = nil
    } catch {
      cloudErrorMessage = error.localizedDescription
    }
  }

  func activateWithLicenseCode() async {
    let trimmed = licenseCodeInput.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      cloudErrorMessage = "Enter a MRLY-XXXX-XXXX-XXXX-XXXX license code."
      return
    }
    isCloudBusy = true
    defer { isCloudBusy = false }

    do {
      let parsedCode = try CrockfordLicenseCode(parsing: trimmed)
      let deviceID = try resolvedOrCreatedDeviceID()
      let publicKey = try identityStore.publicKey()
      let result = try await cloudClient.activate(
        licenseCode: parsedCode,
        slot: selectedActivationSlot,
        deviceId: deviceID,
        publicKey: publicKey
      )
      try applyActivationResult(result)
      licenseCodeInput = ""
      await reconcileCloudTunnel()
      cloudStatusMessage = "Activated \(result.maskedCode) in Slot \(result.slot)."
      cloudErrorMessage = nil
    } catch {
      cloudErrorMessage = error.localizedDescription
    }
  }

  func startCloudTrial() async {
    isCloudBusy = true
    defer { isCloudBusy = false }

    do {
      let deviceID = try resolvedOrCreatedDeviceID()
      let publicKey = try identityStore.publicKey()
      let result = try await cloudClient.startTrial(
        deviceId: deviceID,
        publicKey: publicKey
      )
      try applyActivationResult(result)
      await reconcileCloudTunnel()
      scheduleTrialExpiryWatchdog()
      cloudStatusMessage =
        "90-minute Free Test Drive active! Enable remote sources below and pair your AI client."
      cloudErrorMessage = nil
    } catch {
      cloudErrorMessage = error.localizedDescription
    }
  }

  func endCloudTrial(expired: Bool) async {
    resetCloudAccessSync()
    trialExpiryTask?.cancel()
    trialExpiryTask = nil

    if let deviceID = cloudState.deviceId {
      try? await cloudClient.unbindSlot(deviceId: deviceID, targetDeviceId: deviceID)
    }

    await stopCloudTunnelNow()

    // Deactivate all remote MCP opt-ins so each new test drive requires explicit manual setup.
    for source in policy.remote {
      _ = try? policyStore.setRemoteEnabled(source, enabled: false)
    }
    policy = policyStore.reload()

    let nowEpoch = Int64(Date().timeIntervalSince1970)
    _ = try? identityStore.updateSnapshot { snapshot in
      snapshot.selectedSlot = nil
      snapshot.maskedCode = nil
      snapshot.plan = nil
      snapshot.entitlementState = nil
      snapshot.periodEndEpoch = nil
      snapshot.graceEndEpoch = nil
      snapshot.trialExpiresAtEpoch = nil
      snapshot.cachedEntitlementJWT = nil
      snapshot.cloudBridgeEnabled = false
      for idx in snapshot.pairingAuditLog.indices
      where snapshot.pairingAuditLog[idx].revokedAtEpoch == nil {
        snapshot.pairingAuditLog[idx].revokedAtEpoch = nowEpoch
      }
    }
    cloudState = identityStore.snapshot()
    remoteStatus = nil
    verifiedEntitlement = nil
    slots = []
    grants = []
    activePairingRequest = nil
    incomingPairRequest = nil
    tunnelState = .disconnected
    refreshKeepAwakeConditions()
    cloudErrorMessage = nil
    cloudStatusMessage =
      expired
      ? "Your 90-minute Cloud Bridge test drive ended. All temporary OAuth grants and remote source opt-ins were deactivated."
      : "Test drive ended. All temporary OAuth grants and remote source opt-ins were deactivated."
  }

  func scheduleTrialExpiryWatchdog() {
    trialExpiryTask?.cancel()
    guard let expiresAt = activeTrialExpiresAt else {
      trialExpiryTask = nil
      return
    }
    trialExpiryTask = Task { [weak self] in
      let remaining = expiresAt.timeIntervalSinceNow
      if remaining > 0 {
        let nanos = UInt64(min(remaining, 24 * 3600) * 1_000_000_000)
        try? await Task.sleep(nanoseconds: nanos)
      }
      guard !Task.isCancelled, let self else { return }
      if let currentExp = self.activeTrialExpiresAt, currentExp <= Date() {
        await self.endCloudTrial(expired: true)
      }
    }
  }

  func refreshCloudStatus() async {
    if let expiresAt = activeTrialExpiresAt {
      if expiresAt <= Date() {
        await endCloudTrial(expired: true)
        return
      }
      scheduleTrialExpiryWatchdog()
    }

    guard
      let deviceID = cloudState.deviceId,
      cloudState.selectedSlot != nil || cloudState.cachedEntitlementJWT != nil
    else {
      remoteStatus = nil
      verifiedEntitlement = nil
      slots = []
      grants = []
      cloudErrorMessage = nil
      await stopCloudTunnelNow()
      tunnelState = .disconnected
      refreshKeepAwakeConditions()
      return
    }

    do {
      let endpoint = activeEndpointResolution.apiOrigin
      let status = try await cloudClient.fetchStatus(deviceId: deviceID)
      guard cloudState.deviceId == deviceID, activeEndpointResolution.apiOrigin == endpoint,
        acceptsLicenseEpoch(status)
      else { return }
      try applyRemoteStatus(status, deviceID: deviceID)
      if cloudAccessSync == .idle,
        !CloudAccessSync.matches(policy, deviceID: deviceID, slots: status.devices)
      {
        cloudAccessSync = .unconfirmed
      }
      await reconcileCloudTunnel()
      cloudErrorMessage = nil
    } catch LiveCloudClientError.missingLicenseContext {
      remoteStatus = nil
      verifiedEntitlement = nil
      slots = []
      grants = []
      cloudErrorMessage = nil
      await stopCloudTunnelNow()
      tunnelState = .disconnected
      refreshKeepAwakeConditions()
    } catch CloudBridgeError.deviceNotBound {
      remoteStatus = nil
      verifiedEntitlement = nil
      slots = []
      grants = []
      cloudErrorMessage = nil
      await stopCloudTunnelNow()
      tunnelState = .disconnected
      refreshKeepAwakeConditions()
    } catch {
      verifyCachedEntitlementIfPresent()
      cloudErrorMessage = error.localizedDescription
      await reconcileCloudTunnel()
      refreshKeepAwakeConditions()
    }
  }

  func unbindSlot(_ slotSummary: CloudSlotSummary) async {
    guard let currentDeviceID = cloudState.deviceId else { return }
    isCloudBusy = true
    defer { isCloudBusy = false }

    do {
      try await cloudClient.unbindSlot(
        deviceId: currentDeviceID,
        targetDeviceId: slotSummary.deviceId
      )
      if slotSummary.isCurrentDevice {
        resetCloudAccessSync()
        await stopCloudTunnelNow()
        try identityStore.updateSnapshot { snapshot in
          snapshot.selectedSlot = nil
          snapshot.entitlementState = nil
          snapshot.cachedEntitlementJWT = nil
          snapshot.cloudBridgeEnabled = false
        }
        cloudState = identityStore.snapshot()
        remoteStatus = nil
        verifiedEntitlement = nil
        slots = []
        grants = []
        clearPairingRequest()
        dismissIncomingPairRequest()
        tunnelState = .disconnected
        isTunnelConnected = false
        cloudStatusMessage = "Unbound this Mac from Slot \(slotSummary.slot)."
      } else {
        await refreshCloudStatus()
        cloudStatusMessage = "Unbound Slot \(slotSummary.slot)."
      }
      cloudErrorMessage = nil
      refreshKeepAwakeConditions()
    } catch {
      cloudErrorMessage = error.localizedDescription
    }
  }

  func setCloudBridgeEnabled(_ enabled: Bool) {
    do {
      let updated = try identityStore.updateSnapshot { snapshot in
        snapshot.cloudBridgeEnabled = enabled
      }
      cloudState = updated
      cloudErrorMessage = nil
      refreshKeepAwakeConditions()
      Task { [weak self] in
        await self?.reconcileCloudTunnel()
      }
    } catch {
      cloudErrorMessage = error.localizedDescription
    }
  }

  @discardableResult
  func issuePairingCode() async -> CloudPairingRequest? {
    guard !isCloudBusy, let deviceID = cloudState.deviceId, !policy.remote.isEmpty else {
      return nil
    }
    let endpoint = activeEndpointResolution.apiOrigin
    let before = policy
    isCloudBusy = true
    defer { isCloudBusy = false }
    clearPairingRequest()
    do {
      let request = try await cloudClient.issuePairingCode(deviceId: deviceID)
      guard !Task.isCancelled, deviceID == cloudState.deviceId, policy == before,
        activeEndpointResolution.apiOrigin == endpoint, request.expiresAt > Date()
      else { return nil }
      activePairingRequest = request
      startPairingCountdown(until: request.expiresAt)
      cloudErrorMessage = nil
      return request
    } catch {
      cloudErrorMessage = "Couldn’t get a pairing code. Check your connection and try again."
      return nil
    }
  }

  func confirmActivePairing(approved: Bool) async {
    guard let deviceID = cloudState.deviceId, let request = activePairingRequest else { return }
    isCloudBusy = true
    defer { isCloudBusy = false }

    do {
      try await cloudClient.confirmPairing(
        deviceId: deviceID,
        requestId: request.requestId,
        approved: approved
      )
      clearPairingRequest()
      await refreshCloudStatus()
      cloudStatusMessage =
        approved ? "Paired. Review access under Connected assistants." : "Denied pairing request."
    } catch {
      cloudErrorMessage = error.localizedDescription
    }
  }

  func revokeGrant(_ grant: CloudAuthorizedGrant) async {
    guard let deviceID = cloudState.deviceId, grant.deviceId == deviceID, !isCloudBusy,
      grants.contains(grant)
    else { return }
    isCloudBusy = true
    defer { isCloudBusy = false }

    do {
      policy = try policyStore.setSelections([:], for: grant.identity)
      try await cloudClient.revokeGrant(deviceId: deviceID, grantId: grant.grantId)
      grants.removeAll { $0.grantId == grant.grantId && $0.deviceId == deviceID }
      markPairingAuditRevoked(grantID: grant.grantId)
      await refreshCloudStatus()
      cloudStatusMessage = "Revoked access for \(grant.connectionLabel)."
    } catch {
      cloudErrorMessage = error.localizedDescription
    }
  }

  func openManageAccount() {
    guard
      cloudBridgeEnvironment.isLive,
      isCloudDeviceBound,
      !isCloudTrialActive,
      let deviceID = cloudState.deviceId
    else {
      openExternalURL(activeManageURL)
      return
    }
    Task {
      if let url = try? await cloudClient.requestManageLink(deviceId: deviceID) {
        openExternalURL(url)
      } else {
        openExternalURL(activeManageURL)
      }
    }
  }

  func markPairingAuditRevoked(grantID: String) {
    let nowEpoch = Int64(Date().timeIntervalSince1970)
    if let updated = try? identityStore.updateSnapshot({ snapshot in
      for idx in snapshot.pairingAuditLog.indices
      where snapshot.pairingAuditLog[idx].id == grantID
        && snapshot.pairingAuditLog[idx].revokedAtEpoch == nil
      {
        snapshot.pairingAuditLog[idx].revokedAtEpoch = nowEpoch
      }
    }) {
      cloudState = updated
    }
  }

  func setKeepAwakeOnAC(_ enabled: Bool) {
    do {
      let updated = try identityStore.updateSnapshot { snapshot in
        snapshot.keepAwakeOnAC = enabled
      }
      cloudState = updated
      refreshKeepAwakeConditions()
      cloudErrorMessage = nil
    } catch {
      cloudErrorMessage = error.localizedDescription
    }
  }

  func refreshKeepAwakeConditions() {
    keepAwakeController.refreshPowerSource()
    let entitled = verifiedEntitlement?.isEntitled ?? false
    let tunnelReady = cloudState.cloudBridgeEnabled && entitled && isTunnelConnected
    let permissionsHealthy =
      policy.remote.contains { tccStatuses[$0] == .authorized }

    keepAwakeController.updateConditions(
      optedIn: cloudState.keepAwakeOnAC,
      isEntitled: entitled,
      isTunnelConnected: tunnelReady,
      permissionsHealthy: permissionsHealthy
    )
    keepAwakeState = keepAwakeController.state
  }

  // MARK: - Private Cloud Helpers

  private func resolvedOrCreatedDeviceID() throws -> String {
    if let existing = cloudState.deviceId,
      !existing.isEmpty,
      cloudBridgeEnvironment.isLocalPreview || Self.isLowercaseUUID(existing)
    {
      return existing
    }
    let generated = UUID().uuidString.lowercased()
    cloudState = try identityStore.updateSnapshot { $0.deviceId = generated }
    return generated
  }

  private func applyActivationResult(_ result: CloudActivationResult) throws {
    resetCloudAccessSync()
    cloudState = try identityStore.updateSnapshot { snapshot in
      snapshot.deviceId = result.deviceId
      snapshot.selectedSlot = result.slot
      snapshot.maskedCode = result.maskedCode
      snapshot.trialExpiresAtEpoch = result.trialExpiresAt.map {
        Int64($0.timeIntervalSince1970.rounded(.down))
      }
      snapshot.cloudBridgeEnabled = true
    }
    if result.trialExpiresAt == nil {
      trialExpiryTask?.cancel()
      trialExpiryTask = nil
    }
    try applyRemoteStatus(result.status, deviceID: result.deviceId)
    if !policy.remote.isEmpty {
      Task { await syncRemotePolicyIfBound() }
    }
  }

  func applyRemoteStatus(_ status: CloudRemoteStatus, deviceID: String) throws {
    let knownGrace = status.graceEnd
    let now = Date()
    let pendingCode = activePairingRequest?.pairCode
    var consumedPendingCode = false

    let updated = try identityStore.updateSnapshot { snapshot in
      snapshot.deviceId = deviceID
      snapshot.plan = status.plan
      snapshot.entitlementState = status.state
      snapshot.periodEndEpoch = Int64(status.periodEnd.timeIntervalSince1970.rounded(.down))
      snapshot.graceEndEpoch = status.graceEnd.map {
        Int64($0.timeIntervalSince1970.rounded(.down))
      }
      snapshot.cachedEntitlementJWT = status.entitlementJWT
      snapshot.serverEpoch = status.serverEpoch
      if let selfSlot = status.devices.first(where: { $0.isCurrentDevice })?.slot {
        snapshot.selectedSlot = selfSlot
      }

      // Sync server-returned grants (including direct-bearer pairings) into the persistent audit log.
      // Older installations recorded raw pairing codes. Keep only grant identifiers.
      snapshot.pairingAuditLog = snapshot.pairingAuditLog.map { entry in
        CloudPairingAuditEntry(
          id: entry.id, pairCode: "••••", clientId: entry.clientId,
          origin: entry.origin, sources: entry.sources, pairedAtEpoch: entry.pairedAtEpoch,
          revokedAtEpoch: entry.revokedAtEpoch)
      }
      for grant in status.grants where grant.deviceId == deviceID {
        let revokedEpoch =
          grant.revokedAt.map { Int64($0.timeIntervalSince1970) }
          ?? (grant.isRevoked ? Int64(now.timeIntervalSince1970) : nil)
        if let idx = snapshot.pairingAuditLog.firstIndex(where: {
          $0.id == grant.grantId
        }) {
          if let revokedEpoch, snapshot.pairingAuditLog[idx].revokedAtEpoch == nil {
            snapshot.pairingAuditLog[idx].revokedAtEpoch = revokedEpoch
          }
        } else {
          if let pending = pendingCode,
            let mask = grant.pairCodeMask,
            Self.pairCodeMatchesMask(pending, mask: mask)
          {
            consumedPendingCode = true
          }
          let entry = CloudPairingAuditEntry(
            id: grant.grantId,
            pairCode: "••••",
            clientId: grant.clientId,
            origin: grant.clientName,
            sources: Array(grant.sources).sorted { $0.rawValue < $1.rawValue },
            pairedAtEpoch: Int64((grant.createdAt ?? now).timeIntervalSince1970),
            revokedAtEpoch: revokedEpoch
          )
          snapshot.pairingAuditLog.insert(entry, at: 0)
        }
      }
      if snapshot.pairingAuditLog.count > 100 {
        snapshot.pairingAuditLog = Array(snapshot.pairingAuditLog.prefix(100))
      }
    }
    if consumedPendingCode {
      pairingCountdownTask?.cancel()
      pairingCountdownTask = nil
      activePairingRequest = nil
      pairingSecondsRemaining = 0
    }
    cloudState = updated
    remoteStatus = status
    slots = status.devices
    grants = status.grants.filter { $0.isActive(on: deviceID, at: now) }
    verifyCachedEntitlementIfPresent(knownGraceEnd: knownGrace)
    if !cloudBridgeEnvironment.isLive {
      isTunnelConnected = false
    }
    refreshKeepAwakeConditions()
  }

  private static func pairCodeMatchesMask(_ code: String, mask: String) -> Bool {
    let cParts = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().split(
      separator: "-")
    let mParts = mask.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().split(
      separator: "-")
    guard cParts.count == 3, mParts.count == 3 else { return false }
    return cParts[2] == mParts[2]
  }

  func acceptsLicenseEpoch(_ status: CloudRemoteStatus) -> Bool {
    // Older builds sometimes persisted the tunnel counter here. Only the signed,
    // device-bound entitlement can resolve that mismatch on first refresh.
    if let remoteStatus { return status.serverEpoch >= remoteStatus.serverEpoch }
    if status.serverEpoch >= cloudState.serverEpoch { return true }
    verifyCachedEntitlementIfPresent()
    guard let prior = verifiedEntitlement, prior.licenseId == status.licenseId,
      prior.deviceId == cloudState.deviceId
    else { return false }
    return status.serverEpoch >= prior.epoch
  }

  private func verifyCachedEntitlementIfPresent(knownGraceEnd: Date? = nil) {
    guard let jwt = cloudState.cachedEntitlementJWT,
      let thumbprint = try? identityStore.jwkThumbprint()
    else {
      verifiedEntitlement = nil
      return
    }
    verifiedEntitlement = try? entitlementVerifier.verify(
      jwt,
      expectedThumbprint: thumbprint,
      expectedDeviceId: cloudState.deviceId,
      knownGraceEnd: knownGraceEnd
    )
  }

  private func startPairingCountdown(until expiresAt: Date) {
    pairingCountdownTask?.cancel()
    pairingSecondsRemaining = max(0, Int(ceil(expiresAt.timeIntervalSinceNow)))
    pairingCountdownTask = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(1))
        guard let self, let request = self.activePairingRequest else { break }
        let remaining = max(0, Int(ceil(request.expiresAt.timeIntervalSinceNow)))
        self.pairingSecondsRemaining = remaining
        if remaining == 0 {
          self.clearPairingRequest()
          break
        }
      }
    }
  }

  func clearPairingRequest() {
    pairingCountdownTask?.cancel()
    pairingCountdownTask = nil
    activePairingRequest = nil
    pairingSecondsRemaining = 0
  }
}
