import Foundation

#if os(macOS)
  import Network
  import os
#endif

public enum LocalNetworkPermissionState: String, Codable, Sendable, Equatable {
  case unknown
  case granted
  case denied
}

public struct LocalNetworkPermissionChecker: Sendable {
  public static func checkAndPrompt(timeoutSeconds: TimeInterval = 1.5) async
    -> LocalNetworkPermissionState
  {
    #if os(macOS)
      let clamped = max(0.4, timeoutSeconds)
      return await withCheckedContinuation { continuation in
        let done = OSAllocatedUnfairLock(initialState: false)
        let queue = DispatchQueue(label: "com.mac-relay.permissions.local-network")
        let browser = NWBrowser(
          for: .bonjour(type: "_http._tcp", domain: "local."),
          using: NWParameters()
        )

        @Sendable func finish(_ result: LocalNetworkPermissionState) {
          let shouldResume = done.withLock { already -> Bool in
            if already { return false }
            already = true
            return true
          }
          guard shouldResume else { return }
          browser.stateUpdateHandler = nil
          browser.cancel()
          continuation.resume(returning: result)
        }

        browser.stateUpdateHandler = { state in
          switch state {
          case .ready:
            finish(.granted)
          case .waiting(let err), .failed(let err):
            if Self.isPolicyDeniedError(err) {
              finish(.denied)
            }
          default:
            break
          }
        }

        browser.start(queue: queue)
        queue.asyncAfter(deadline: .now() + clamped) {
          finish(.unknown)
        }
      }
    #else
      return .unknown
    #endif
  }

  #if os(macOS)
    private static func isPolicyDeniedError(_ err: NWError) -> Bool {
      if case .dns(let code) = err, code == -65570 {
        return true
      }
      if case .posix(let posixCode) = err, posixCode == .EPERM {
        return true
      }
      let desc = "\(err)".lowercased()
      return desc.contains("policydenied") || desc.contains("-65570")
        || desc.contains("policy denied")
    }
  #endif
}
