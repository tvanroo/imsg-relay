import Foundation
import RelayMCP
import RelayReadModel

/// The tunnel can be online while this Mac's source permissions are still awaiting confirmation.
enum CloudAccessSync: Equatable {
  case idle, sending, retrying, unavailable, temporary, account, unconfirmed

  var busy: Bool { self == .sending || self == .retrying }

  var explanation: String {
    switch self {
    case .idle: return ""
    case .sending: return "Updating Cloud Bridge…"
    case .retrying: return "Cloud Bridge didn’t respond. Trying again…"
    case .unavailable:
      return
        "Cloud Bridge can’t accept the new source settings yet. Keep your choices and check again later."
    case .temporary:
      return
        "Cloud Bridge couldn’t confirm the change. Check your internet connection and try again."
    case .account:
      return "Check that this Mac is still connected to your Cloud Bridge account."
    case .unconfirmed:
      return "Cloud Bridge hasn’t confirmed these settings. Try sending them again."
    }
  }

  var action: String {
    switch self {
    case .unavailable: "Check again"
    case .account: "Manage account"
    default: "Try again"
    }
  }

  static func failure(_ error: any Error, expanded: Bool) -> Self {
    switch error {
    case CloudBridgeError.invalidPolicy where expanded:
      return .unavailable
    case CloudBridgeError.licenseNotActive(let state) where expanded && state.allowsBridgeExecution:
      // The service may reject expanded settings before rollout even with an active license.
      return .unavailable
    case CloudBridgeError.invalidCredentials, CloudBridgeError.licenseNotActive,
      CloudBridgeError.deviceNotBound, LiveCloudClientError.missingLicenseContext:
      return .account
    default: return retryDelay(error) == nil ? .unconfirmed : .temporary
    }
  }

  static func matches(
    _ policy: MCPPolicySnapshot, deviceID: String, slots: [CloudSlotSummary]
  ) -> Bool {
    let matching = slots.filter { $0.isCurrentDevice && $0.deviceId == deviceID }
    guard matching.count == 1, let slot = matching.first else { return false }
    return slot.remoteSources == policy.remote
      && slot.remoteContentSources == policy.remoteContentSources
      && (!policy.local.contains(where: \.isExpanded) || slot.catalogRevision == 2)
  }

  private static func retryDelay(_ error: any Error) -> Int? {
    switch error {
    case let error as URLError:
      switch error.code {
      case .timedOut, .networkConnectionLost, .cannotConnectToHost, .notConnectedToInternet,
        .cannotFindHost, .dnsLookupFailed:
        return 1
      default: return nil
      }
    case LiveCloudClientError.rateLimited(let after):
      return max(1, after ?? 2)
    case LiveCloudClientError.httpError(let code, _, let after)
    where [408, 429, 500, 502, 503, 504].contains(code):
      return max(1, after ?? 1)
    default: return nil
    }
  }

  /// At most one automatic replay. Both writes carry the original version or grant revision.
  /// Never replay after an edit, change of account, or a longer server-requested delay.
  @MainActor static func withRetry<T>(
    current: () -> Bool, retrying: () -> Void = {},
    sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
    operation: () async throws -> T
  ) async throws -> T {
    guard current(), !Task.isCancelled else { throw CancellationError() }
    do {
      return try await operation()
    } catch {
      guard let delay = retryDelay(error), delay <= 4, current(), !Task.isCancelled else {
        throw error
      }
      retrying()
      try await sleep(.seconds(delay))
      guard current(), !Task.isCancelled else { throw CancellationError() }
      return try await operation()
    }
  }
}
