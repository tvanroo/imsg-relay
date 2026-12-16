import Foundation

#if os(macOS)
  import Network

  /// Ephemeral localhost HTTP listener for receiving a single Google OAuth2 redirect callback.
  actor OAuthLoopbackServer {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.imsg-relay.oauth-loopback")
    private var continuation: CheckedContinuation<[String: String], Error>?
    private var receivedParams: [String: String]?
    private var stopped = false

    init() throws {
      let params = NWParameters.tcp
      params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
      self.listener = try NWListener(using: params)
    }

    func start() async throws -> UInt16 {
      try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, Error>) in
        let resumed = LockedFlag()
        listener.stateUpdateHandler = { state in
          switch state {
          case .ready:
            if resumed.trySet(), let port = self.listener.port?.rawValue {
              cont.resume(returning: port)
            }
          case .failed(let error):
            if resumed.trySet() {
              cont.resume(throwing: GoogleOAuthError.listenerFailed(error.localizedDescription))
            }
          default:
            break
          }
        }
        listener.newConnectionHandler = { connection in
          Task { await self.handleConnection(connection) }
        }
        listener.start(queue: queue)
      }
    }

    func waitForCallback() async throws -> [String: String] {
      guard !stopped else { throw GoogleOAuthError.cancelled }
      if let receivedParams {
        return receivedParams
      }
      return try await withCheckedThrowingContinuation { cont in
        self.continuation = cont
      }
    }

    func stop() {
      stopped = true
      listener.cancel()
      if let cont = continuation {
        continuation = nil
        cont.resume(throwing: GoogleOAuthError.cancelled)
      }
    }

    private func handleConnection(_ connection: NWConnection) {
      connection.start(queue: queue)
      connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
        let rawRequest = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let firstLine =
          rawRequest.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
        let parts = firstLine.split(separator: " ")
        let target = parts.count >= 2 ? String(parts[1]) : "/"

        var queryMap: [String: String] = [:]
        if let components = URLComponents(string: "http://127.0.0.1\(target)"),
          let items = components.queryItems
        {
          for item in items {
            queryMap[item.name] = item.value ?? ""
          }
        }

        let html = """
          <!doctype html>
          <html><head><meta charset="utf-8"><title>Mac Relay sign-in</title>
          <style>body{font-family:-apple-system,system-ui,sans-serif;padding:48px;text-align:center;color:#1d1d1f;}
          h1{font-size:22px;margin-bottom:8px;}p{color:#6e6e73;}</style></head>
          <body><h1>Return to Mac Relay</h1>
          <p>Mac Relay will check the account and permissions. You can close this tab.</p></body></html>
          """
        let response =
          "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n"
          + "Content-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
        connection.send(
          content: Data(response.utf8),
          completion: .contentProcessed { _ in
            connection.cancel()
          })

        Task {
          await self.deliver(params: queryMap)
        }
      }
    }

    private func deliver(params: [String: String]) {
      guard receivedParams == nil else { return }
      receivedParams = params
      if let cont = continuation {
        continuation = nil
        cont.resume(returning: params)
      }
    }
  }

  private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var set = false

    func trySet() -> Bool {
      lock.lock()
      defer { lock.unlock() }
      if set { return false }
      set = true
      return true
    }
  }
#endif
