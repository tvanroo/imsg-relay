import CryptoKit
import Foundation
import RelayCore
import RelayMCP
import RelayReadModel

// MARK: - Local Harness Management

extension RelayMCPViewModel {
  func refreshHarnesses() async {
    isRefreshingHarnesses = true
    defer { isRefreshingHarnesses = false }

    harnessDetections = await harnessService.detectAll()
    do {
      receiptsByHarness = try receiptStore.loadAll()
    } catch {
      mcpErrorMessage = "Failed to load harness receipts: \(error.localizedDescription)"
    }
  }

  func previewInstall(for harness: HarnessID, replaceConflicting: Bool = false) async {
    harnessBusyID = harness
    defer { harnessBusyID = nil }
    do {
      let plan = try await harnessService.previewInstall(
        for: harness,
        replaceConflicting: replaceConflicting
      )
      activePlanReplaceConflicting = replaceConflicting
      activePlan = plan
      mcpErrorMessage = nil
    } catch {
      mcpErrorMessage = error.localizedDescription
    }
  }

  func installHarness(_ harness: HarnessID, replaceConflicting: Bool = false) async {
    harnessBusyID = harness
    defer { harnessBusyID = nil }
    do {
      let outcome = try await harnessService.install(
        for: harness,
        replaceConflicting: replaceConflicting,
        preferCLI: false
      )
      if let receipt = outcome.receipt {
        try receiptStore.save(receipt)
      }
      activePlan = nil
      harnessMessages[harness] =
        outcome.plan.willModify
        ? "Installed. \(harness.restartHint)"
        : "Already configured."
      mcpErrorMessage = nil
      await refreshHarnesses()
    } catch {
      mcpErrorMessage = error.localizedDescription
    }
  }

  func removeHarness(_ harness: HarnessID) async {
    harnessBusyID = harness
    defer { harnessBusyID = nil }
    do {
      let resolvedPath = try harnessService.environment.resolveTargetPath(for: harness)
      let targetPath =
        receiptsByHarness[harness]?.targetPath
        ?? harnessDetections.first(where: { $0.harness == harness })?.targetPath
        ?? resolvedPath
      let receipt =
        receiptsByHarness[harness]
        ?? HarnessInstallReceipt(
          harness: harness,
          targetPath: targetPath,
          previousEntryJSONOrTOML: nil
        )
      let outcome = try await harnessService.undo(receipt: receipt, preferCLI: false)
      try receiptStore.remove(for: harness)
      harnessMessages[harness] =
        outcome.restoredPreviousEntry
        ? "Removed Mac Relay and restored previous entry."
        : "Removed Mac Relay from configuration."
      mcpErrorMessage = nil
      await refreshHarnesses()
    } catch {
      mcpErrorMessage = error.localizedDescription
    }
  }

  func probeClient(_ harness: HarnessID) async {
    harnessBusyID = harness
    defer { harnessBusyID = nil }
    let result = await harnessService.probeClientRegistration(for: harness)
    switch result {
    case .notApplicable:
      harnessMessages[harness] = "CLI probe not applicable for \(harness.displayName)."
    case .cliUnavailable:
      harnessMessages[harness] = "CLI binary not found on PATH."
    case .passed(let summary):
      let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
      harnessMessages[harness] =
        trimmed.isEmpty
        ? "CLI probe passed."
        : "CLI probe passed: \(String(trimmed.prefix(120)))"
    case .failed(let reason):
      harnessMessages[harness] = "CLI probe failed: \(reason)"
    }
  }

  func probeLocalMCPServer() async {
    isProbingServer = true
    defer { isProbingServer = false }
    do {
      let source = policy.local.first ?? .messages
      let result = try await harnessService.probeServer(
        profile: .serverDiscover,
        source: source.rawValue,
        limit: 5
      )
      serverProbeResult = result
      mcpErrorMessage = nil
    } catch {
      serverProbeResult = nil
      mcpErrorMessage = "Local MCP server probe failed: \(error.localizedDescription)"
    }
  }
}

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
      cloudStatusMessage = "Activated \(result.maskedCode) in Slot \(result.slot)."
      cloudErrorMessage = nil
    } catch {
      cloudErrorMessage = error.localizedDescription
    }
  }

  func refreshCloudStatus() async {
    guard let deviceID = cloudState.deviceId else {
      remoteStatus = nil
      verifiedEntitlement = nil
      slots = []
      grants = []
      isTunnelConnected = false
      refreshKeepAwakeConditions()
      return
    }

    do {
      let status = try await cloudClient.fetchStatus(deviceId: deviceID)
      try applyRemoteStatus(status, deviceID: deviceID)
      cloudErrorMessage = nil
    } catch CloudBridgeError.deviceNotBound where isUsingMockCloudClient {
      verifyCachedEntitlementIfPresent()
      isTunnelConnected = false
      refreshKeepAwakeConditions()
    } catch {
      verifyCachedEntitlementIfPresent()
      cloudErrorMessage = error.localizedDescription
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
      isTunnelConnected = enabled && (verifiedEntitlement?.isEntitled ?? false)
      cloudErrorMessage = nil
      refreshKeepAwakeConditions()
    } catch {
      cloudErrorMessage = error.localizedDescription
    }
  }

  func issuePairingCode() async {
    guard let deviceID = cloudState.deviceId else {
      cloudErrorMessage = "Activate this Mac before pairing a remote AI client."
      return
    }
    isCloudBusy = true
    defer { isCloudBusy = false }

    do {
      let request = try await cloudClient.issuePairingCode(deviceId: deviceID)
      activePairingRequest = request
      startPairingCountdown(until: request.expiresAt)
      cloudErrorMessage = nil
    } catch {
      cloudErrorMessage = error.localizedDescription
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
      cloudStatusMessage = approved ? "Approved pairing request." : "Denied pairing request."
      cloudErrorMessage = nil
    } catch {
      cloudErrorMessage = error.localizedDescription
    }
  }

  func revokeGrant(_ grant: CloudAuthorizedGrant) async {
    guard let deviceID = cloudState.deviceId else { return }
    isCloudBusy = true
    defer { isCloudBusy = false }

    do {
      try await cloudClient.revokeGrant(deviceId: deviceID, grantId: grant.grantId)
      await refreshCloudStatus()
      cloudStatusMessage = "Revoked access for \(grant.clientName)."
      cloudErrorMessage = nil
    } catch {
      cloudErrorMessage = error.localizedDescription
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
      !policy.remote.isEmpty && policy.remote.allSatisfy { tccStatuses[$0] == .authorized }

    keepAwakeController.updateConditions(
      optedIn: cloudState.keepAwakeOnAC,
      isEntitled: entitled,
      isTunnelConnected: tunnelReady,
      permissionsHealthy: permissionsHealthy
    )
    keepAwakeState = keepAwakeController.state
  }

  func handleWillSleep() {
    keepAwakeController.handleWillSleep()
    keepAwakeState = keepAwakeController.state
  }

  func handleDidWake() {
    keepAwakeController.handleDidWake()
    keepAwakeState = keepAwakeController.state
    refreshKeepAwakeConditions()
  }

  func teardownKeepAwake() {
    pairingCountdownTask?.cancel()
    pairingCountdownTask = nil
    keepAwakeController.teardown()
    keepAwakeState = keepAwakeController.state
  }

  func syncRemotePolicyIfBound() async {
    guard let deviceID = cloudState.deviceId else { return }
    do {
      _ = try await cloudClient.syncRemotePolicy(deviceId: deviceID, policy: policy)
    } catch CloudBridgeError.deviceNotBound where isUsingMockCloudClient {
      return
    } catch CloudBridgeError.stalePolicyVersion {
      return
    } catch {
      cloudErrorMessage = error.localizedDescription
    }
  }

  // MARK: - Private Cloud Helpers

  private func resolvedOrCreatedDeviceID() throws -> String {
    if let existing = cloudState.deviceId, !existing.isEmpty {
      return existing
    }
    let thumbprint = try identityStore.jwkThumbprint()
    let generated = "mac-\(thumbprint.prefix(16))"
    cloudState = try identityStore.updateSnapshot { $0.deviceId = generated }
    return generated
  }

  private func applyActivationResult(_ result: CloudActivationResult) throws {
    cloudState = try identityStore.updateSnapshot { snapshot in
      snapshot.deviceId = result.deviceId
      snapshot.selectedSlot = result.slot
      snapshot.maskedCode = result.maskedCode
      snapshot.cloudBridgeEnabled = true
    }
    try applyRemoteStatus(result.status, deviceID: result.deviceId)
    if !policy.remote.isEmpty {
      Task { await syncRemotePolicyIfBound() }
    }
  }

  private func applyRemoteStatus(_ status: CloudRemoteStatus, deviceID: String) throws {
    let knownGrace = status.graceEnd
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
    }
    cloudState = updated
    remoteStatus = status
    slots = status.devices
    grants = status.grants
    verifyCachedEntitlementIfPresent(knownGraceEnd: knownGrace)
    isTunnelConnected =
      cloudState.cloudBridgeEnabled && (verifiedEntitlement?.isEntitled ?? false)
    refreshKeepAwakeConditions()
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
          break
        }
      }
    }
  }

  private func clearPairingRequest() {
    pairingCountdownTask?.cancel()
    pairingCountdownTask = nil
    activePairingRequest = nil
    pairingSecondsRemaining = 0
  }
}
