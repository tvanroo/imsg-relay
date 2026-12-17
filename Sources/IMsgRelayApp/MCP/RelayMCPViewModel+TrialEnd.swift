import Foundation
import RelayMCP
import RelayReadModel

extension RelayMCPViewModel {
  var trialShutdownRequired: Bool {
    isEndingTrial || trialEndIssue != nil || cloudState.trialEndPending
      || (activeTrialExpiresAt.map { $0 <= Date() } ?? false)
  }

  func endCloudTrial(expired: Bool) async {
    guard !isTornDown, !isEndingTrial, !activatingCloud,
      let end = activeTrialExpiresAt, !expired || end <= Date(),
      sameTrial(as: identityStore.snapshot())
    else { return }
    isEndingTrial = true
    defer { isEndingTrial = false }
    trialExpiryTask?.cancel()
    trialExpiryTask = nil
    resetCloudAccessSync()
    cloudStatusRequest = nil
    cloudStatusMessage = nil
    cloudErrorMessage = nil
    trialEndIssue = nil
    clearPairingRequest()
    clearIncomingPairRequest()
    clearBrowserHandoff()
    grants = []
    remoteStatus = nil
    verifiedEntitlement = nil
    slots = []
    cloudState.cloudBridgeEnabled = false
    cloudState.trialEndPending = true

    // Keep the device proof available until the service acknowledges early termination.
    let saved = saveTrialStop()
    await stopCloudTunnelNow()
    guard sameTrial(as: identityStore.snapshot()) else { return }
    guard saved else {
      trialEndIssue =
        "Remote access stopped here. Check free space and file access on this Mac, then try again to save the change."
      if end > Date() { scheduleTrialExpiryWatchdog() }
      return
    }
    if end > Date() {
      guard let device = cloudState.deviceId, isCloudDeviceBound else {
        trialEndIssue =
          "Remote access is off here. We can’t confirm the early stop. The test drive will close when its timer ends."
        scheduleTrialExpiryWatchdog()
        return
      }
      do {
        try await cloudClient.unbindSlot(deviceId: device, targetDeviceId: device)
      } catch {
        guard sameTrial(as: identityStore.snapshot()) else { return }
        if end > Date() {
          trialEndIssue =
            "Remote access is off here. We couldn’t confirm the early stop. Try again or let the timer finish."
          scheduleTrialExpiryWatchdog()
          return
        }
      }
    }
    guard sameTrial(as: identityStore.snapshot()) else { return }
    finishTrial()
  }

  private func sameTrial(as snapshot: CloudStateSnapshot) -> Bool {
    snapshot.deviceId == cloudState.deviceId && snapshot.trialExpiresAtEpoch != nil
      && snapshot.trialExpiresAtEpoch == cloudState.trialExpiresAtEpoch
  }

  private func saveTrialStop() -> Bool {
    var saved = true
    do {
      cloudState = try identityStore.updateSnapshot { snapshot in
        guard sameTrial(as: snapshot) else { throw CancellationError() }
        snapshot.trialEndPending = true
        snapshot.cloudBridgeEnabled = false
      }
    } catch {
      saved = false
    }
    do {
      // This also narrows per-assistant remote resources, preserving local approvals.
      policy = try policyStore.update {
        $0.remote = []
        $0.setRemotePreviewAllowed(false)
      }
    } catch {
      policy = policyStore.reload()
      saved = false
    }
    return saved && policy.remote.isEmpty && !policy.photoPreviewAllowed
  }

  private func finishTrial() {
    let now = Int64(Date().timeIntervalSince1970)
    do {
      cloudState = try identityStore.updateSnapshot { snapshot in
        guard sameTrial(as: snapshot) else { throw CancellationError() }
        snapshot.selectedSlot = nil
        snapshot.maskedCode = nil
        snapshot.plan = nil
        snapshot.entitlementState = nil
        snapshot.periodEndEpoch = nil
        snapshot.graceEndEpoch = nil
        snapshot.trialExpiresAtEpoch = nil
        snapshot.trialEndPending = false
        snapshot.cachedEntitlementJWT = nil
        snapshot.cloudBridgeEnabled = false
        for idx in snapshot.pairingAuditLog.indices
        where snapshot.pairingAuditLog[idx].revokedAtEpoch == nil {
          snapshot.pairingAuditLog[idx].revokedAtEpoch = now
        }
      }
      tunnelState = .disconnected
      refreshKeepAwakeConditions()
      cloudStatusMessage =
        "Test drive ended. Remote access is off. Local permissions are unchanged."
    } catch {
      trialEndIssue =
        "Remote access is off. Check free space and file access on this Mac, then try again to finish."
    }
  }

  func scheduleTrialExpiryWatchdog() {
    trialExpiryTask?.cancel()
    trialExpiryTask = nil
    guard let end = activeTrialExpiresAt, !isTornDown else { return }
    trialExpiryTask = Task { [weak self] in
      while end > Date() {
        let seconds = max(0, min(end.timeIntervalSinceNow, 60))
        do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
      }
      guard !Task.isCancelled, let self, self.activeTrialExpiresAt == end else { return }
      self.trialExpiryTask = nil
      await self.endCloudTrial(expired: true)
    }
  }
}
