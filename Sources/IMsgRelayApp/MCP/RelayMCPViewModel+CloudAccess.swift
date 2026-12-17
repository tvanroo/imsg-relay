import Foundation
import RelayMCP
import RelayReadModel

extension RelayMCPViewModel {
  func setAllSources(_ enabled: Bool, remote: Bool) {
    guard !isCloudBusy, !remote || !trialShutdownRequired else { return }
    do {
      let previous = policy.policyVersion
      policy = try policyStore.update { snapshot in
        SourceBulkPolicy.setAll(enabled, remote: remote, in: &snapshot)
      }
      mcpErrorMessage = nil
      guard previous != policy.policyVersion else { return }
      refreshKeepAwakeConditions()
      Task {
        await pushPolicyVersionToTunnel(policy.policyVersion)
        await syncRemotePolicyIfBound()
      }
    } catch {
      mcpErrorMessage = "Couldn’t save the changes on this Mac. Review your choices and try again."
    }
  }

  func resetCloudAccessSync() {
    cloudAccessAttempt = nil
    cloudAccessSync = .idle
  }

  @discardableResult
  func syncRemotePolicyIfBound() async -> Bool {
    guard !trialShutdownRequired, let deviceID = cloudState.deviceId, isCloudDeviceBound,
      !isTornDown
    else { return false }
    let requested = policy
    let endpoint = activeEndpointResolution.apiOrigin
    let attempt = UUID()
    cloudAccessAttempt = attempt
    cloudAccessSync = .sending
    func current() -> Bool {
      cloudAccessAttempt == attempt && isCloudDeviceBound && !isTornDown
        && cloudState.deviceId == deviceID && activeEndpointResolution.apiOrigin == endpoint
        && policy.policyVersion == requested.policyVersion
        && policyStore.reload().policyVersion == requested.policyVersion
    }
    defer {
      if cloudAccessAttempt == attempt {
        cloudAccessAttempt = nil
        if cloudAccessSync.busy { cloudAccessSync = .unconfirmed }
      }
    }
    do {
      let confirmation: (version: Int, sessionEpoch: Int?) = try await CloudAccessSync.withRetry(
        current: current, retrying: { self.cloudAccessSync = .retrying },
        operation: {
          if let client = self.cloudClient as? LiveCloudBridgeClient {
            let reply = try await client.syncRemotePolicyWithSession(
              deviceId: deviceID, policy: requested)
            return (reply.version, reply.sessionEpoch)
          }
          return (
            try await self.cloudClient.syncRemotePolicy(deviceId: deviceID, policy: requested), nil
          )
        })
      guard current(), confirmation.version == requested.policyVersion else { return false }
      await pushPolicyVersionToTunnel(confirmation.version, sessionEpoch: confirmation.sessionEpoch)
      let generation = grantGeneration
      let status = try await CloudAccessSync.withRetry(
        current: current, retrying: { self.cloudAccessSync = .retrying },
        operation: {
          try await self.cloudClient.fetchStatus(deviceId: deviceID)
        })
      guard current(), generation == grantGeneration, acceptsLicenseEpoch(status) else {
        return false
      }
      try applyRemoteStatus(status, deviceID: deviceID)
      guard CloudAccessSync.matches(requested, deviceID: deviceID, slots: status.devices)
      else { return false }
      cloudAccessSync = .idle
      await reconcileCloudTunnel()
      return current()
    } catch {
      if current() {
        cloudAccessSync = .failure(error, expanded: requested.local.contains(where: \.isExpanded))
      }
      return false
    }
  }

}
