import CryptoKit
import Foundation
import RelayMCP
import SwiftUI

enum CloudBridgeEnvironment: String, CaseIterable, Identifiable, Codable, Sendable {
  case localPreview
  case staging
  case production

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .localPreview:
      return "Local Preview (Mock)"
    case .staging:
      return "Staging (staging-api.mac-relay.com)"
    case .production:
      return "Production (api.mac-relay.com)"
    }
  }

  var shortLabel: String {
    switch self {
    case .localPreview: return "Local Preview"
    case .staging: return "Staging"
    case .production: return "Production"
    }
  }

  var endpointBadgeLabel: String {
    switch self {
    case .localPreview: return "Local Mock Sandbox"
    case .staging: return "Live Staging Endpoint"
    case .production: return "Live Production Endpoint"
    }
  }

  var badgeTint: Color {
    switch self {
    case .localPreview: return .purple
    case .staging: return .orange
    case .production: return .green
    }
  }

  var isLocalPreview: Bool {
    self == .localPreview
  }

  var isLive: Bool {
    !isLocalPreview
  }

  var defaultAPIOrigin: URL {
    switch self {
    case .localPreview, .production:
      return URL(string: "https://api.mac-relay.com")!
    case .staging:
      return URL(string: "https://staging-api.mac-relay.com")!
    }
  }

  var defaultManageURL: URL {
    switch self {
    case .localPreview, .production:
      return URL(string: "https://mac-relay.com/manage")!
    case .staging:
      return URL(string: "https://staging.mac-relay.com/manage")!
    }
  }

  var defaultPricingURL: URL {
    switch self {
    case .localPreview, .production:
      return URL(string: "https://mac-relay.com/pricing")!
    case .staging:
      return URL(string: "https://staging.mac-relay.com/pricing")!
    }
  }

  var pinnedEntitlementPublicKeysByKID: [String: Curve25519.Signing.PublicKey] {
    switch self {
    case .staging:
      return CloudPinnedTrustDefaults.entitlementPublicKeys(for: .staging)
    case .production:
      return CloudPinnedTrustDefaults.entitlementPublicKeys(for: .production)
    case .localPreview:
      return [:]
    }
  }

  var pinnedGatewayPublicKey: Curve25519.Signing.PublicKey? {
    switch self {
    case .staging:
      return CloudPinnedTrustDefaults.gatewayPublicKey(for: .staging)
    case .production:
      return CloudPinnedTrustDefaults.gatewayPublicKey(for: .production)
    case .localPreview:
      return nil
    }
  }
}

enum CloudEndpointOverrideError: Error, Equatable, Sendable, LocalizedError {
  case invalidURL
  case insecureNonLoopbackScheme

  var errorDescription: String? {
    switch self {
    case .invalidURL:
      return
        "Enter a valid URL with a scheme and host (for example https://staging-api.mac-relay.com)."
    case .insecureNonLoopbackScheme:
      return
        "Custom endpoints must use https:// (http:// is allowed only for localhost or 127.0.0.1)."
    }
  }
}

struct CloudBridgeEndpointResolution: Equatable, Sendable {
  let apiOrigin: URL
  let allowsInsecureLocalTransport: Bool
  let isCustomOverride: Bool
}

@MainActor
final class CloudBridgeEnvironmentStore {
  static let environmentDefaultsKey = "macRelay.cloudBridge.environment"
  static let customEndpointDefaultsKey = "macRelay.cloudBridge.customEndpointURL"

  private let defaults: UserDefaults

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
  }

  // This label is only for the Mac UI. Two apps can share a client and callback.
  private func labelKey(
    deviceID: String, clientID: String, grantID: String, in environment: CloudBridgeEnvironment
  )
    -> String
  {
    let fields = [environment.rawValue, deviceID, clientID, grantID]
    let data = Data(fields.map { "\($0.utf8.count):\($0)" }.joined().utf8)
    return "macRelay.connectionLabel." + Data(SHA256.hash(data: data)).base64EncodedString()
  }

  func nickname(for grant: CloudAuthorizedGrant, in environment: CloudBridgeEnvironment) -> String {
    let key = labelKey(
      deviceID: grant.deviceId, clientID: grant.clientId, grantID: grant.grantId, in: environment)
    return defaults.string(forKey: key) ?? ""
  }

  func setNickname(
    _ value: String, for grant: CloudAuthorizedGrant, in environment: CloudBridgeEnvironment
  ) {
    setNickname(
      value, deviceID: grant.deviceId, clientID: grant.clientId, grantID: grant.grantId,
      in: environment)
  }

  func setNickname(
    _ value: String, deviceID: String, clientID: String, grantID: String,
    in environment: CloudBridgeEnvironment
  ) {
    let key = labelKey(deviceID: deviceID, clientID: clientID, grantID: grantID, in: environment)
    let clean = MessageConnection.label(value, suffix: "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if clean.isEmpty {
      defaults.removeObject(forKey: key)
    } else {
      defaults.set(String(clean.prefix(32)), forKey: key)
    }
  }

  func loadEnvironment() -> CloudBridgeEnvironment {
    guard let raw = defaults.string(forKey: Self.environmentDefaultsKey),
      let parsed = CloudBridgeEnvironment(rawValue: raw)
    else {
      return .production
    }
    return parsed
  }

  func saveEnvironment(_ environment: CloudBridgeEnvironment) {
    defaults.set(environment.rawValue, forKey: Self.environmentDefaultsKey)
  }

  func loadCustomEndpointOverride() -> String {
    defaults.string(forKey: Self.customEndpointDefaultsKey) ?? ""
  }

  func saveCustomEndpointOverride(_ rawValue: String) {
    let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
      defaults.removeObject(forKey: Self.customEndpointDefaultsKey)
    } else {
      defaults.set(trimmed, forKey: Self.customEndpointDefaultsKey)
    }
  }

  func resolveEndpoint(
    for environment: CloudBridgeEnvironment,
    customOverride: String
  ) -> CloudBridgeEndpointResolution {
    guard environment.isLive else {
      return CloudBridgeEndpointResolution(
        apiOrigin: environment.defaultAPIOrigin,
        allowsInsecureLocalTransport: false,
        isCustomOverride: false
      )
    }
    if case .success(let overrideURL?) = Self.validateCustomEndpoint(customOverride) {
      let isHTTP = overrideURL.scheme?.lowercased() == "http"
      return CloudBridgeEndpointResolution(
        apiOrigin: overrideURL,
        allowsInsecureLocalTransport: isHTTP,
        isCustomOverride: true
      )
    }
    return CloudBridgeEndpointResolution(
      apiOrigin: environment.defaultAPIOrigin,
      allowsInsecureLocalTransport: false,
      isCustomOverride: false
    )
  }

  static func validateCustomEndpoint(
    _ rawValue: String
  ) -> Result<URL?, CloudEndpointOverrideError> {
    let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return .success(nil) }
    guard let url = URL(string: trimmed),
      let scheme = url.scheme?.lowercased(),
      let host = url.host?.lowercased(),
      !host.isEmpty
    else {
      return .failure(.invalidURL)
    }
    if scheme == "https" {
      return .success(url)
    }
    if scheme == "http" {
      let loopbackHosts: Set<String> = ["localhost", "127.0.0.1", "::1", "[::1]"]
      guard loopbackHosts.contains(host) else {
        return .failure(.insecureNonLoopbackScheme)
      }
      return .success(url)
    }
    return .failure(.invalidURL)
  }
}

extension CloudTunnelConnectionState {
  var displayLabel: String {
    switch self {
    case .disconnected: return "Disconnected"
    case .connecting: return "Connecting"
    case .connected: return "Connected"
    case .sleeping: return "Sleeping"
    case .stopped: return "Stopped"
    }
  }

  var tintColor: Color {
    switch self {
    case .disconnected: return .secondary
    case .connecting: return .orange
    case .connected: return .green
    case .sleeping: return .indigo
    case .stopped: return .gray
    }
  }

  var systemImage: String {
    switch self {
    case .disconnected: return "bolt.slash"
    case .connecting: return "arrow.triangle.2.circlepath"
    case .connected: return "lock.shield.fill"
    case .sleeping: return "moon.zzz.fill"
    case .stopped: return "stop.circle"
    }
  }
}
