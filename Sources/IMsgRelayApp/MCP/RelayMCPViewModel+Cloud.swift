import Foundation
import RelayCore
import RelayMCP
import RelayReadModel

extension RelayMCPViewModel {
  @discardableResult
  func refreshCloudStatus() async -> Bool {
    await refreshCloudStatus { try await self.cloudClient.fetchStatus(deviceId: $0) }
  }

  func refreshCloudStatus(
    fetch: (String) async throws -> CloudRemoteStatus
  ) async -> Bool {
    guard !isTornDown, !isEndingTrial, !activatingCloud else { return false }
    if trialShutdownRequired {
      await endCloudTrial(expired: !isCloudTrialActive)
      return false
    }
    let request = UUID()
    cloudStatusRequest = request
    defer { if cloudStatusRequest == request { cloudStatusRequest = nil } }
    if let expiresAt = activeTrialExpiresAt {
      if expiresAt <= Date() {
        await endCloudTrial(expired: true)
        return false
      }
      scheduleTrialExpiryWatchdog()
    }
    guard let deviceID = cloudState.deviceId,
      cloudState.selectedSlot != nil || cloudState.cachedEntitlementJWT != nil
    else {
      await clearUnavailableCloudStatus()
      return false
    }

    let endpoint = activeEndpointResolution.apiOrigin
    func current() -> Bool {
      !isTornDown && cloudStatusRequest == request && cloudState.deviceId == deviceID
        && activeEndpointResolution.apiOrigin == endpoint
    }
    do {
      let status = try await fetch(deviceID)
      guard current(), acceptsLicenseEpoch(status) else { return false }
      try applyRemoteStatus(status, deviceID: deviceID)
      if cloudAccessSync == .idle,
        !CloudAccessSync.matches(policy, deviceID: deviceID, slots: status.devices)
      {
        cloudAccessSync = .unconfirmed
      }
      cloudErrorMessage = nil
      await reconcileCloudTunnel()
      return true
    } catch {
      guard current() else { return false }
      switch error {
      case LiveCloudClientError.missingLicenseContext, CloudBridgeError.deviceNotBound:
        await clearUnavailableCloudStatus()
      default:
        verifyCachedEntitlementIfPresent()
        cloudErrorMessage = error.localizedDescription
        await reconcileCloudTunnel()
        refreshKeepAwakeConditions()
      }
      return false
    }
  }

  private func clearUnavailableCloudStatus() async {
    remoteStatus = nil
    verifiedEntitlement = nil
    slots = []
    grants = []
    cloudErrorMessage = nil
    await stopCloudTunnelNow()
    guard remoteStatus == nil else { return }
    tunnelState = .disconnected
    refreshKeepAwakeConditions()
  }

  func unbindSlot(_ slotSummary: CloudSlotSummary) async {
    guard !trialShutdownRequired, let currentDeviceID = cloudState.deviceId else { return }
    if slotSummary.isCurrentDevice, activeTrialExpiresAt != nil {
      await endCloudTrial(expired: false)
      return
    }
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
        clearIncomingPairRequest()
        clearBrowserHandoff()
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
    guard !trialShutdownRequired else { return }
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
  func issuePairingCode(
    directAccess: CloudDirectAccess = CloudDirectAccess(sources: [], preview: false)
  ) async -> CloudPairingRequest? {
    guard !cloudAccessSync.busy,
      directAccess.sources.isSubset(of: DirectPairingDraft.eligible(policy)),
      !directAccess.preview
        || (policy.photoPreviewAllowed
          && !directAccess.sources.isDisjoint(with: [.photos, .immich]))
    else { return nil }
    guard !isCloudBusy, !trialShutdownRequired, cloudPromptAvailability.isConnected,
      cloudState.cloudBridgeEnabled,
      let deviceID = cloudState.deviceId,
      !policy.supportedRemoteSources.isEmpty || directAccess.assistantSend
        || directAccess.assistantReceive
    else {
      return nil
    }
    let endpoint = activeEndpointResolution.apiOrigin
    let before = policy
    isCloudBusy = true
    defer { isCloudBusy = false }
    clearPairingRequest()
    if directAccess.assistantSend || directAccess.assistantReceive {
      guard await syncRemotePolicyIfBound(), !Task.isCancelled, !trialShutdownRequired,
        cloudState.cloudBridgeEnabled, deviceID == cloudState.deviceId,
        activeEndpointResolution.apiOrigin == endpoint, policy == before
      else {
        return nil
      }
    }
    do {
      let request = try await cloudClient.issuePairingCode(
        deviceId: deviceID, directAccess: directAccess, oneTime: true)
      guard AssistantSetupPrompt.valid(request), cloudPromptAvailability.isConnected,
        request.requestedSources == directAccess.sources,
        request.requestsPhotoPreview == directAccess.preview,
        request.requestsAssistantSend == directAccess.assistantSend,
        request.requestsAssistantReceive == directAccess.assistantReceive
      else { return nil }
      guard !Task.isCancelled, !trialShutdownRequired, cloudState.cloudBridgeEnabled,
        deviceID == cloudState.deviceId, !cloudAccessSync.busy, policy == before,
        activeEndpointResolution.apiOrigin == endpoint, request.expiresAt > Date()
      else { return nil }
      activePairingRequest = request
      clearIncomingPairRequest()
      clearBrowserHandoff()
      startPairingCountdown(request)
      cloudErrorMessage = nil
      return request
    } catch {
      return nil
    }
  }

  func confirmActivePairing(_ request: CloudPairingRequest, approved: Bool) async {
    guard isUsingMockCloudClient, !isCloudBusy, !isTornDown,
      let deviceID = cloudState.deviceId, request == activePairingRequest,
      !request.requestId.isEmpty, request.expiresAt > Date()
    else { return }
    isCloudBusy = true
    defer { isCloudBusy = false }
    do {
      try await cloudClient.confirmPairing(
        deviceId: deviceID, requestId: request.requestId, approved: approved)
      guard !isTornDown, deviceID == cloudState.deviceId, request == activePairingRequest else {
        return
      }
      clearPairingRequest()
      await refreshCloudStatus()
    } catch {
      guard !isTornDown, deviceID == cloudState.deviceId, request == activePairingRequest else {
        return
      }
      cloudErrorMessage = "Couldn’t update the preview. Try again."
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
      let label = assistantAccess(for: grant).displayLabel
      grants.removeAll { $0.grantId == grant.grantId && $0.deviceId == deviceID }
      environmentStore.setNickname("", for: grant, in: cloudBridgeEnvironment)
      markPairingAuditRevoked(grantID: grant.grantId)
      await refreshCloudStatus()
      cloudStatusMessage = "Revoked access for \(label)."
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
    if consumedPendingCode { clearPairingRequest() }
    cloudState = updated
    remoteStatus = status
    slots = status.devices
    grants = status.grants.filter { $0.isActive(on: deviceID, at: now) }
    reconcileBrowserHandoff()
    verifyCachedEntitlementIfPresent(knownGraceEnd: knownGrace)
    confirmMailGrants()
    if !cloudBridgeEnvironment.isLive {
      isTunnelConnected = false
    }
    refreshKeepAwakeConditions()
  }

  static func pairCodeMatchesMask(_ code: String, mask: String) -> Bool {
    let cParts = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().split(
      separator: "-")
    let mParts = mask.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().split(
      separator: "-")
    // The service masks both old and single-use codes with two groups and a suffix.
    guard mParts.count == 3, mParts.last?.count == 4,
      cParts.count == 3 || (cParts.count == 4 && cParts.first == "mrx1")
    else { return false }
    return cParts.last == mParts.last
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

  private func startPairingCountdown(_ request: CloudPairingRequest) {
    let expiresAt = request.expiresAt
    pairingCountdownTask?.cancel()
    pairingSecondsRemaining = max(0, Int(ceil(expiresAt.timeIntervalSinceNow)))
    pairingCountdownTask = Task { [weak self] in
      while !Task.isCancelled {
        do { try await Task.sleep(for: .seconds(1)) } catch { return }
        guard let self, self.activePairingRequest == request else { return }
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
    nextPairingDraft = nil
    pairingCountdownTask?.cancel()
    pairingCountdownTask = nil
    activePairingRequest = nil
    pairingSecondsRemaining = 0
  }
}
