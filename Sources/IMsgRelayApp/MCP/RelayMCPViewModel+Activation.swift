import Foundation
import RelayCore
import RelayMCP
import RelayReadModel

extension RelayMCPViewModel {
  func handleIncomingURL(_ url: URL) {
    if let code = AssistantDeviceCode.link(url) {
      chooseForAssistant(code)
      return
    }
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
    guard !isCloudBusy, !activatingCloud, !trialShutdownRequired else { return }
    isCloudBusy = true
    activatingCloud = true
    defer {
      isCloudBusy = false
      activatingCloud = false
      scheduleTrialExpiryWatchdog()
    }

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
    guard !isCloudBusy, !activatingCloud, !trialShutdownRequired else { return }
    isCloudBusy = true
    activatingCloud = true
    defer {
      isCloudBusy = false
      activatingCloud = false
      scheduleTrialExpiryWatchdog()
    }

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
    guard !isCloudBusy, !activatingCloud, !trialShutdownRequired else { return }
    isCloudBusy = true
    activatingCloud = true
    defer {
      isCloudBusy = false
      activatingCloud = false
      scheduleTrialExpiryWatchdog()
    }

    do {
      let deviceID = try resolvedOrCreatedDeviceID()
      let publicKey = try identityStore.publicKey()
      let result = try await cloudClient.startTrial(
        deviceId: deviceID,
        publicKey: publicKey
      )
      try applyActivationResult(result)
      await reconcileCloudTunnel()
      cloudStatusMessage =
        "90-minute Free Test Drive active! Enable remote sources below and pair your AI client."
      cloudErrorMessage = nil
    } catch {
      cloudErrorMessage = error.localizedDescription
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
      snapshot.trialEndPending = false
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
