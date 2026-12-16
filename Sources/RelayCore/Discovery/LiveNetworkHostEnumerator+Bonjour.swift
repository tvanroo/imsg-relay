import Foundation

#if os(macOS)
  import Darwin
  import Network
  import os

  extension LiveNetworkHostEnumerator {
    static func enumerateBonjour(types: [String]) async -> [DiscoveryHostCandidate] {
      let uniqueTypes = Array(Set(types))
      var collected: [DiscoveryHostCandidate] = []

      await withTaskGroup(of: [(serviceName: String, type: String, endpoint: NWEndpoint)].self) {
        group in
        for svcType in uniqueTypes {
          group.addTask {
            await browseSingleBonjourType(svcType, timeoutSeconds: 0.85)
          }
        }

        var rawEndpoints: [(serviceName: String, type: String, endpoint: NWEndpoint)] = []
        for await batch in group {
          rawEndpoints.append(contentsOf: batch)
        }

        let capped = Array(rawEndpoints.prefix(24))
        await withTaskGroup(of: DiscoveryHostCandidate?.self) { resolveGroup in
          for item in capped {
            resolveGroup.addTask {
              await resolveBonjourEndpoint(
                serviceName: item.serviceName,
                type: item.type,
                endpoint: item.endpoint,
                timeoutSeconds: 0.65
              )
            }
          }
          for await candidate in resolveGroup {
            if let candidate {
              collected.append(candidate)
            }
          }
        }
      }

      return collected
    }

    private static func browseSingleBonjourType(
      _ type: String,
      timeoutSeconds: TimeInterval
    ) async -> [(serviceName: String, type: String, endpoint: NWEndpoint)] {
      await withCheckedContinuation { continuation in
        let done = OSAllocatedUnfairLock(initialState: false)
        let items = OSAllocatedUnfairLock(
          initialState: [(serviceName: String, type: String, endpoint: NWEndpoint)]()
        )
        let queue = DispatchQueue(label: "com.mac-relay.discovery.bonjour.\(type)")
        let browser = NWBrowser(
          for: .bonjour(type: type, domain: "local."),
          using: NWParameters()
        )

        @Sendable func finish() {
          let shouldResume = done.withLock { already -> Bool in
            if already { return false }
            already = true
            return true
          }
          guard shouldResume else { return }
          browser.stateUpdateHandler = nil
          browser.browseResultsChangedHandler = nil
          browser.cancel()
          let snapshot = items.withLock { $0 }
          continuation.resume(returning: snapshot)
        }

        browser.browseResultsChangedHandler = { results, _ in
          items.withLock { list in
            for res in results {
              if case .service(let name, let svcType, _, _) = res.endpoint {
                if !list.contains(where: { $0.serviceName == name && $0.type == svcType }) {
                  list.append((name, svcType, res.endpoint))
                }
              }
            }
          }
        }

        browser.stateUpdateHandler = { state in
          if case .failed = state {
            finish()
          }
        }

        browser.start(queue: queue)
        queue.asyncAfter(deadline: .now() + timeoutSeconds) {
          finish()
        }
      }
    }

    private static func resolveBonjourEndpoint(
      serviceName: String,
      type: String,
      endpoint: NWEndpoint,
      timeoutSeconds: TimeInterval
    ) async -> DiscoveryHostCandidate? {
      await withCheckedContinuation { continuation in
        let done = OSAllocatedUnfairLock(initialState: false)
        let queue = DispatchQueue(label: "com.mac-relay.discovery.bonjour.resolve")
        let conn = NWConnection(to: endpoint, using: .tcp)

        @Sendable func finish(_ result: DiscoveryHostCandidate?) {
          let shouldResume = done.withLock { already -> Bool in
            if already { return false }
            already = true
            return true
          }
          guard shouldResume else { return }
          conn.stateUpdateHandler = nil
          conn.cancel()
          continuation.resume(returning: result)
        }

        conn.stateUpdateHandler = { state in
          switch state {
          case .ready:
            if case .hostPort(let host, let port)? = conn.currentPath?.remoteEndpoint {
              let rawHost: String
              switch host {
              case .ipv4(let addr):
                rawHost = stripScopeID("\(addr)")
              case .ipv6:
                finish(nil)
                return
              case .name(let hostname, _):
                rawHost = hostname
              @unknown default:
                finish(nil)
                return
              }
              let cleanHost = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: ". \t\n\r"))
              guard !cleanHost.isEmpty else {
                finish(nil)
                return
              }
              finish(
                DiscoveryHostCandidate(
                  host: cleanHost,
                  origin: .bonjour,
                  suggestedLabel: "Bonjour (\(serviceName))",
                  advertisedPort: Int(port.rawValue),
                  bonjourServiceType: type,
                  friendlyName: serviceName
                )
              )
            } else {
              finish(nil)
            }
          case .failed, .cancelled:
            finish(nil)
          default:
            break
          }
        }

        conn.start(queue: queue)
        queue.asyncAfter(deadline: .now() + timeoutSeconds) {
          finish(nil)
        }
      }
    }

    private static func stripScopeID(_ ip: String) -> String {
      if let pct = ip.firstIndex(of: "%") {
        return String(ip[..<pct])
      }
      return ip
    }
  }
#endif
