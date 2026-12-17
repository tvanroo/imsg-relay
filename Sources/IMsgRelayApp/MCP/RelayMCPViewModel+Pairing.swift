import Foundation
import RelayMCP
import RelayReadModel

/// A button acts on one presentation, including when a client reconnects with the same ID.
struct PairingReview: Equatable {
  let id = UUID()
  let request: CloudPairingRequest
  let deviceID: String
  let tunnelID: UUID
  let endpoint: URL
  let epoch: Int
  let policyVersion: Int

  var originCaption: String {
    if CloudTunnelClient.isNativePairingOrigin(request.origin) {
      return "Local app on the device running your browser. App identity unverified."
    }
    return request.origin == "https://oauth-redirect.googleusercontent.com"
      ? "Google account linking" : "Assistant address"
  }
}

struct BrowserPairingStep: Equatable {
  let slot: Int?
  let expiresAt: Date

  var connectAction: String {
    guard let slot, slot > 0 else { return "Connect for this Mac" }
    return "Connect Mac \(slot)"
  }
}

extension RelayMCPViewModel {
  var browserStep: BrowserPairingStep? {
    guard let review = browserHandoff else { return nil }
    return BrowserPairingStep(slot: cloudState.selectedSlot, expiresAt: review.request.expiresAt)
  }

  private static let deniedMessage = "Connection request denied."
  private static let expiredMessage = "This request expired. Start again in your browser."
  private static let missingMessage =
    "This request is no longer available. Start again in your browser."
  var pairingNeedsRetry: Bool { cloudErrorMessage == Self.retryMessage }

  private static let retryMessage =
    "Couldn’t confirm your choice. Check your connection and try again."

  private func clearPairingFeedback() {
    if cloudStatusMessage == Self.deniedMessage { cloudStatusMessage = nil }
    if let message = cloudErrorMessage,
      [Self.expiredMessage, Self.missingMessage, Self.retryMessage].contains(message)
    {
      cloudErrorMessage = nil
    }
  }

  func handleIncomingPairRequest(_ request: CloudPairingRequest, for tunnelID: UUID) {
    guard activeTunnelID == tunnelID, let deviceID = cloudState.deviceId,
      let endpoint = activeTunnelEndpointURL, endpoint == activeEndpointResolution.apiOrigin,
      isTunnelConnected, isCloudDeviceBound, cloudState.cloudBridgeEnabled,
      !isTornDown, !isSystemSleeping, !request.requestId.isEmpty, request.expiresAt > Date()
    else { return }
    if let current = incomingReview ?? browserHandoff,
      current.tunnelID == tunnelID, current.deviceID == deviceID,
      current.request.requestId == request.requestId
    {
      return
    }
    clearIncomingPairRequest()
    clearBrowserHandoff()
    clearPairingFeedback()
    let review = PairingReview(
      request: request, deviceID: deviceID, tunnelID: tunnelID, endpoint: endpoint,
      epoch: cloudState.serverEpoch, policyVersion: policy.policyVersion)
    incomingReview = review
    incomingPairSecondsRemaining = Int(ceil(request.expiresAt.timeIntervalSinceNow))
    pairingPanel?.show(review, model: self)
    incomingPairCountdownTask = Task { [weak self] in
      while !Task.isCancelled {
        do { try await Task.sleep(for: .seconds(1)) } catch { return }
        guard let self, self.incomingReview == review else { return }
        guard self.isCurrentReview(review) else {
          self.clearIncomingPairRequest()
          return
        }
        self.incomingPairSecondsRemaining = max(
          0, Int(ceil(request.expiresAt.timeIntervalSinceNow)))
        if self.incomingPairSecondsRemaining == 0 {
          self.clearPairingFeedback()
          return
        }
      }
    }
  }

  private func isCurrentReview(_ review: PairingReview) -> Bool {
    !isTornDown && !isSystemSleeping && isTunnelConnected && isCloudDeviceBound
      && cloudState.cloudBridgeEnabled && incomingReview == review
      && cloudState.deviceId == review.deviceID && activeTunnelID == review.tunnelID
      && activeTunnelEndpointURL == review.endpoint
      && activeEndpointResolution.apiOrigin == review.endpoint
      && cloudState.serverEpoch == review.epoch && policy.policyVersion == review.policyVersion
  }

  func confirmIncomingPairing(_ review: PairingReview, approved: Bool) async {
    await confirmIncomingPairing(review, approved: approved) { device, request, decision in
      try await self.cloudClient.confirmPairing(
        deviceId: device, requestId: request, approved: decision)
    }
  }

  func confirmIncomingPairing(
    _ review: PairingReview, approved: Bool, send: (String, String, Bool) async throws -> Void
  ) async {
    guard !isCloudBusy, !Task.isCancelled, isCurrentReview(review),
      review.request.expiresAt > Date()
    else { return }
    isCloudBusy = true
    defer { isCloudBusy = false }
    cloudStatusMessage = nil
    cloudErrorMessage = nil
    let existingGrants = Set(grants.map(\.grantId))
    do {
      try await send(review.deviceID, review.request.requestId, approved)
      guard isCurrentReview(review), !Task.isCancelled else { return }
      guard review.request.expiresAt > Date() else {
        clearIncomingPairRequest()
        cloudErrorMessage = Self.expiredMessage
        return
      }
      if approved {
        // The server has only confirmed this Mac. The user still chooses sources in the browser.
        browserHandoff = review
        clearIncomingPairRequest()
        initialPairingGrants = existingGrants
        reconcileBrowserHandoff()
        if browserHandoff == review { watchForBrowserConsent(review) }
      } else {
        clearIncomingPairRequest()
        cloudStatusMessage = Self.deniedMessage
      }
    } catch {
      guard isCurrentReview(review), !Task.isCancelled else { return }
      guard review.request.expiresAt > Date() else {
        clearIncomingPairRequest()
        cloudErrorMessage = Self.expiredMessage
        return
      }
      switch error {
      case CloudBridgeError.pairingNotFound, CloudBridgeError.pairingExpired:
        clearIncomingPairRequest()
        cloudErrorMessage = Self.missingMessage
      default:
        cloudErrorMessage = Self.retryMessage
      }
    }
  }

  func dismissIncomingPairRequest(_ review: PairingReview) {
    guard incomingReview == review else { return }
    clearIncomingPairRequest()
  }

  func clearIncomingPairRequest() {
    if cloudErrorMessage == Self.retryMessage { cloudErrorMessage = nil }
    incomingPairCountdownTask?.cancel()
    incomingPairCountdownTask = nil
    if let review = incomingReview, review != browserHandoff { pairingPanel?.dismiss(review) }
    incomingReview = nil
    incomingPairSecondsRemaining = 0
  }

  // The review panel can outlive Cloud Bridge. Keep one bounded check per confirmation,
  // even if the user switches to AI Assistants or closes the panel.
  private func watchForBrowserConsent(_ review: PairingReview) {
    browserHandoffTask?.cancel()
    browserHandoffTask = Task { [weak self] in
      while !Task.isCancelled && self?.browserHandoff == review {
        let remaining = max(0, review.request.expiresAt.timeIntervalSinceNow)
        do { try await Task.sleep(for: .seconds(min(4, remaining))) } catch { return }
        guard let self, !Task.isCancelled, self.browserHandoff == review else { return }
        self.reconcileBrowserHandoff()
        guard self.browserHandoff == review else { return }
        if !self.isSystemSleeping { await self.refreshAfterBrowserConsent() }
      }
    }
  }

  func clearBrowserHandoff() {
    browserHandoffTask?.cancel()
    browserHandoffTask = nil
    if let review = browserHandoff { pairingPanel?.dismiss(review) }
    browserHandoff = nil
    initialPairingGrants = []
  }

  func refreshAfterBrowserConsent() async {
    guard !Task.isCancelled, !isSystemSleeping, !isTornDown else { return }
    guard let review = browserHandoff else {
      if activePairingRequest?.oneTime == true, !isCloudBusy, cloudState.cloudBridgeEnabled,
        cloudStatusRequest == nil
      {
        await refreshCloudStatus()
      }
      return
    }
    guard cloudState.cloudBridgeEnabled, cloudState.deviceId == review.deviceID,
      activeEndpointResolution.apiOrigin == review.endpoint,
      review.request.expiresAt > Date()
    else {
      clearBrowserHandoff()
      return
    }
    guard !isCloudBusy, cloudStatusRequest == nil else { return }
    await refreshCloudStatus()
  }

  func reconcileBrowserHandoff(at now: Date = Date()) {
    guard let review = browserHandoff else { return }
    guard cloudState.deviceId == review.deviceID,
      activeEndpointResolution.apiOrigin == review.endpoint,
      review.request.expiresAt > now
    else {
      clearBrowserHandoff()
      return
    }
    if grants.contains(where: {
      $0.clientId == review.request.clientId && $0.isActive(on: review.deviceID, at: now)
        && !initialPairingGrants.contains($0.grantId)
    }) {
      if activePairingRequest?.oneTime == true { clearPairingRequest() }
      clearBrowserHandoff()
    }
  }
}
