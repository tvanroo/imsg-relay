import Foundation
import RelayCore
import RelayMCP
import RelayReadModel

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
    clearPairingRequest()
    clearIncomingPairRequest()
    clearBrowserHandoff()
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
}
