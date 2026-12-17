import Foundation
import RelayReadModel

public enum LiveCloudClientError: Error, LocalizedError, Equatable, Sendable {
  case invalidBaseURL, missingLicenseContext
  case invalidDeviceID(String)
  case invalidResponse(String)
  case insecureTunnelURL(String)
  case rateLimited(retryAfterSeconds: Int?)
  case httpError(statusCode: Int, code: String?, retryAfterSeconds: Int?)

  public var errorDescription: String? {
    switch self {
    case .invalidBaseURL:
      return "Cloud Bridge endpoint URL is invalid."
    case .missingLicenseContext:
      return "This Mac is not activated with a Mac Relay Cloud license yet."
    case .invalidDeviceID:
      return "Local device identity is invalid. Reset and re-activate this Mac."
    case .invalidResponse(let detail):
      return "Unexpected response from Mac Relay Cloud (\(detail))."
    case .insecureTunnelURL:
      return "Cloud Bridge rejected an insecure tunnel URL."
    case .rateLimited(let retry):
      if let retry {
        return "Too many requests to Mac Relay Cloud. Try again in \(retry)s."
      }
      return "Too many requests to Mac Relay Cloud. Please wait a moment and try again."
    case .httpError(let statusCode, let code, _):
      if let code, !code.isEmpty {
        return "Mac Relay Cloud returned HTTP \(statusCode) (\(code))."
      }
      return "Mac Relay Cloud returned HTTP \(statusCode)."
    }
  }
}

extension LiveCloudBridgeClient {
  static func isLowercaseUUID(_ value: String) -> Bool {
    value.count == 36 && UUID(uuidString: value)?.uuidString.lowercased() == value
  }

  func parseDevices(from payload: MCPJSONValue, currentDeviceId: String)
    -> [CloudSlotSummary]
  {
    (payload["devices"]?.arrayValue ?? []).compactMap { x -> CloudSlotSummary? in
      guard let id = x["deviceId"]?.stringValue, let s = x["slot"]?.intValue else { return nil }
      let remote = (try? CloudGrantConsent.sourceSet(x["remote"])) ?? []
      let content = (try? CloudGrantConsent.sourceSet(x["remoteContentSources"])) ?? []
      return .init(
        deviceId: id, slot: Int(s), lastSeen: x["lastSeen"]?.epochDate,
        remoteSources: remote, isCurrentDevice: id == currentDeviceId,
        remoteContentSources: content.intersection(remote).filter(\.isExpanded),
        catalogRevision: Int(x["catalogRevision"]?.intValue ?? 1))
    }
  }

  func parseManage(_ m: MCPJSONValue, v: VerifiedEntitlement, jwt: String?, devId: String)
    throws -> CloudRemoteStatus
  {
    guard let plan = m["plan"]?.stringValue,
      let st = m["state"]?.stringValue.flatMap(CloudEntitlementState.init),
      let end = m["periodEnd"]?.epochDate
    else { throw LiveCloudClientError.invalidResponse("Invalid /v1/manage payload.") }
    let slots = parseDevices(from: m, currentDeviceId: devId)
    let grants = try CloudGrantConsent.decodeGrants(from: m)
    return .init(
      licenseId: v.licenseId, plan: CloudPlan(rawValue: plan), state: st, periodEnd: end,
      graceEnd: m["graceEnd"]?.epochDate, serverEpoch: v.epoch, entitlementJWT: jwt, devices: slots,
      grants: grants)
  }
}

extension MCPJSONValue {
  var epochDate: Date? { intValue.map(Date.epochSeconds) }
}

extension Date {
  static func epochSeconds(_ s: Int64) -> Date {
    .init(timeIntervalSince1970: Double(s))
  }
}
