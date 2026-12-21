import AppKit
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
  var accessApproved = false
  var partialMessage: String?

  var connectAction: String {
    guard let slot, slot > 0 else { return "Connect for this Mac" }
    return "Connect Mac \(slot)"
  }
}

extension RelayMCPViewModel {
  var validatedPairingNickname: String? {
    let name = pairingNickname.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty, name.count <= 32, name.utf8.count <= 160,
      MessageConnection.label(name, suffix: "") == name
    else { return nil }
    return name
  }

  var pendingAssistantApproval: PairingReview? {
    guard let review = incomingReview, incomingPairSecondsRemaining > 0,
      review.request.expiresAt > Date(), isCurrentReview(review)
    else { return nil }
    return review
  }

  var browserStep: BrowserPairingStep? {
    guard let review = browserHandoff else { return nil }
    return BrowserPairingStep(
      slot: cloudState.selectedSlot, expiresAt: review.request.expiresAt,
      accessApproved: review.request.grantId != nil,
      partialMessage: partialPairing?.grant == review.request.grantId ? partialPairingMessage : nil)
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
    if let grant = request.grantId, partialPairing?.grant == grant,
      partialPairing?.device == deviceID, partialPairing?.endpoint == endpoint
    {
      return
    }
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
    if request.grantId != nil {
      pairingNickname = suggestedName(for: request)
      pairingSelection = initialPairingSelection(for: review)
      let sources = pairingSelection.available
      pairingResourcesTask = Task { [weak self, policy] in
        let catalog = await PairingSelection.load(sources, policy: policy)
        guard !Task.isCancelled, let self, self.isCurrentReview(review) else { return }
        self.pairingSelection.catalog = catalog
      }
    }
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
    await confirmAccess(review, approved: approved) { device, request, access in
      try await self.cloudClient.approvePairing(
        deviceId: device, requestId: request, access: access)
    }
  }

  func confirmAccess(
    _ review: PairingReview, approved: Bool,
    approve: (String, String, CloudPairingAccess) async throws -> String
  ) async {
    await confirmIncomingPairing(review, approved: approved) { device, request, decision in
      if decision, let grant = review.request.grantId {
        guard
          let nickname = self.validatedPairingNickname,
          let selected = self.pairingSelection.decision(for: review.request, policy: self.policy),
          selected.canApprove, self.policyStore.reload() == self.policy,
          !self.grants.contains(where: { $0.grantId == grant })
        else { throw CloudBridgeError.staleGrantRevision }
        let confirmed = try await approve(device, request, selected.access)
        // Once the gateway confirms, this request cannot be retried. A local failure
        // leaves scoped reads denied and must not be presented as a network failure.
        guard confirmed == grant else {
          if self.incomingReview == review {
            if self.nextPairingDraft?.matches(review) == true { self.clearPairingRequest() }
            self.clearIncomingPairRequest()
            self.cloudErrorMessage =
              "Couldn’t verify this approval. Check AI Assistants before starting a new connection."
          }
          return
        }
        guard self.isCurrentReview(review), !Task.isCancelled,
          review.request.expiresAt > Date(), self.policyStore.reload() == self.policy,
          selected == self.pairingSelection.decision(for: review.request, policy: self.policy)
        else {
          self.recordPartialPairing(review, localSaveFailed: !selected.selections.isEmpty)
          if self.incomingReview == review { self.clearIncomingPairRequest() }
          return
        }
        if self.nextPairingDraft?.matches(review) == true { self.clearPairingRequest() }
        self.environmentStore.setNickname(
          nickname, deviceID: device, clientID: review.request.clientId, grantID: grant,
          in: self.cloudBridgeEnvironment)
        if !selected.selections.isEmpty {
          do {
            self.policy = try self.policyStore.setSelections(
              selected.selections, for: .remote(deviceID: device, grantID: grant), grantRevision: 1)
          } catch {
            self.recordPartialPairing(review, localSaveFailed: true)
          }
        }
        return
      }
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
        if approved && review.request.grantId != nil {
          recordPartialPairing(
            review, localSaveFailed: partialPairing?.grant == review.request.grantId)
          return
        }
        cloudErrorMessage = Self.expiredMessage
        return
      }
      if approved {
        // The browser completes the OAuth redirect. Older gateways also ask for sources there.
        browserHandoff = review
        // Keep the browser handoff visible without covering the browser’s Connect button.
        if review.request.grantId != nil { pairingPanel?.window?.level = .normal }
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
    pairingResourcesTask?.cancel()
    pairingResourcesTask = nil
    pairingSelection = PairingSelection()
    pairingNickname = ""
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
        if review.request.grantId != nil, review.request.expiresAt <= Date(),
          !self.isSystemSleeping, !self.isCloudBusy, self.cloudStatusRequest == nil
        {
          // A client can redeem just before the deadline. Look for this exact grant one last time.
          await self.refreshCloudStatus()
          guard self.browserHandoff == review else { return }
        }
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
      activeEndpointResolution.apiOrigin == review.endpoint
    else {
      clearBrowserHandoff()
      return
    }
    guard !isCloudBusy, cloudStatusRequest == nil else { return }
    if review.request.expiresAt <= Date() { reconcileBrowserHandoff() }
    await refreshCloudStatus()
  }

  func reconcileBrowserHandoff(at now: Date = Date()) {
    guard let review = browserHandoff else { return }
    guard cloudState.deviceId == review.deviceID,
      activeEndpointResolution.apiOrigin == review.endpoint
    else {
      clearBrowserHandoff()
      return
    }
    if grants.contains(where: {
      (review.request.grantId == nil || review.request.grantId == $0.grantId)
        && $0.clientId == review.request.clientId && $0.isActive(on: review.deviceID, at: now)
        && !initialPairingGrants.contains($0.grantId)
    }) {
      if review.request.grantId == nil, activePairingRequest?.oneTime == true {
        clearPairingRequest()
      }
      clearBrowserHandoff()
    } else if review.request.expiresAt <= now {
      recordPartialPairing(review, localSaveFailed: partialPairing?.grant == review.request.grantId)
      clearBrowserHandoff()
    }
  }
}
