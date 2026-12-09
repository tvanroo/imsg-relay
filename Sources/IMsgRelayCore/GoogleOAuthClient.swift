import CryptoKit
import Foundation

#if os(macOS)
  import AppKit
  import Network
#endif

public struct GoogleOAuthTokens: Codable, Sendable, Equatable {
  public let accessToken: String
  public let refreshToken: String
  public let expiresAt: Date
  public let scope: String
  public let tokenType: String

  public init(
    accessToken: String,
    refreshToken: String,
    expiresAt: Date,
    scope: String,
    tokenType: String = "Bearer"
  ) {
    self.accessToken = accessToken
    self.refreshToken = refreshToken
    self.expiresAt = expiresAt
    self.scope = scope
    self.tokenType = tokenType
  }

  public var isExpired: Bool {
    Date().addingTimeInterval(60) >= expiresAt
  }
}

public enum GoogleOAuthError: Error, LocalizedError, Sendable {
  case missingClientID
  case notAuthenticated
  case invalidCallback(String)
  case tokenExchangeFailed(Int, String)
  case listenerFailed(String)
  case cancelled

  public var errorDescription: String? {
    switch self {
    case .missingClientID:
      return "Google OAuth Client ID is not configured."
    case .notAuthenticated:
      return "Not signed in to Google. Run `imsg relay auth` or sign in from Settings -> Account."
    case .invalidCallback(let detail):
      return "OAuth callback failed: \(detail)"
    case .tokenExchangeFailed(let code, let body):
      return "Google token exchange failed (HTTP \(code)): \(body)"
    case .listenerFailed(let detail):
      return "Could not start local OAuth loopback server: \(detail)"
    case .cancelled:
      return "OAuth sign-in was cancelled."
    }
  }
}

public actor GoogleOAuthClient {
  public static let requiredScopes: [String] = [
    "https://www.googleapis.com/auth/gmail.insert",
    "https://www.googleapis.com/auth/gmail.labels",
    "https://www.googleapis.com/auth/gmail.readonly",
    "https://www.googleapis.com/auth/contacts",
    "https://www.googleapis.com/auth/userinfo.email",
  ]

  public static let tokensAccountKey = "google-oauth-tokens"
  public static let clientSecretAccountKey = "google-oauth-client-secret"

  private let secretStore: any SecretStoring
  private let session: URLSession
  private var cachedTokens: GoogleOAuthTokens?

  public init(
    secretStore: any SecretStoring = KeychainStore(),
    session: URLSession = .shared
  ) {
    self.secretStore = secretStore
    self.session = session
  }

  public func saveClientSecret(_ secret: String) throws {
    let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
      try secretStore.deleteSecret(account: Self.clientSecretAccountKey)
    } else {
      try secretStore.saveSecret(Data(trimmed.utf8), account: Self.clientSecretAccountKey)
    }
  }

  public func loadClientSecret() throws -> String? {
    guard let data = try secretStore.loadSecret(account: Self.clientSecretAccountKey) else {
      return nil
    }
    return String(data: data, encoding: .utf8)
  }

  public func hasClientSecret() -> Bool {
    ((try? loadClientSecret()) ?? nil)?.isEmpty == false
  }

  public func currentTokens() throws -> GoogleOAuthTokens? {
    if let cachedTokens {
      return cachedTokens
    }
    guard let data = try secretStore.loadSecret(account: Self.tokensAccountKey) else {
      return nil
    }
    let decoded = try JSONDecoder().decode(GoogleOAuthTokens.self, from: data)
    cachedTokens = decoded
    return decoded
  }

  public func isSignedIn() -> Bool {
    (try? currentTokens()) != nil
  }

  public func signOut() throws {
    cachedTokens = nil
    try secretStore.deleteSecret(account: Self.tokensAccountKey)
  }

  public func validAccessToken(clientID: String) async throws -> String {
    guard !clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw GoogleOAuthError.missingClientID
    }
    guard let tokens = try currentTokens() else {
      throw GoogleOAuthError.notAuthenticated
    }
    if !tokens.isExpired {
      return tokens.accessToken
    }
    let refreshed = try await refreshAccessToken(
      refreshToken: tokens.refreshToken,
      clientID: clientID,
      existingScope: tokens.scope
    )
    try persistTokens(refreshed)
    return refreshed.accessToken
  }

  #if os(macOS)
    /// Runs an interactive PKCE loopback OAuth flow in the user's default browser.
    /// Returns the authenticated user's email address and persisted tokens.
    public func authorizeInteractive(
      clientID: String,
      clientSecret: String? = nil,
      openURL: (@Sendable (URL) -> Void)? = nil
    ) async throws -> (email: String, tokens: GoogleOAuthTokens) {
      let cleanClientID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !cleanClientID.isEmpty else {
        throw GoogleOAuthError.missingClientID
      }

      if let clientSecret, !clientSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        try saveClientSecret(clientSecret)
      }

      let verifier = Self.generateCodeVerifier()
      let challenge = Self.codeChallenge(for: verifier)
      let state = Self.generateRandomBase64URL(byteCount: 24)

      let server = try OAuthLoopbackServer()
      let port = try await server.start()
      let redirectURI = "http://127.0.0.1:\(port)/oauth2callback"

      var components = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
      components.queryItems = [
        URLQueryItem(name: "client_id", value: cleanClientID),
        URLQueryItem(name: "redirect_uri", value: redirectURI),
        URLQueryItem(name: "response_type", value: "code"),
        URLQueryItem(name: "scope", value: Self.requiredScopes.joined(separator: " ")),
        URLQueryItem(name: "code_challenge", value: challenge),
        URLQueryItem(name: "code_challenge_method", value: "S256"),
        URLQueryItem(name: "state", value: state),
        URLQueryItem(name: "access_type", value: "offline"),
        URLQueryItem(name: "prompt", value: "consent"),
      ]
      guard let authURL = components.url else {
        await server.stop()
        throw GoogleOAuthError.invalidCallback("Failed to build Google authorization URL.")
      }

      if let openURL {
        openURL(authURL)
      } else {
        _ = await MainActor.run {
          NSWorkspace.shared.open(authURL)
        }
      }

      let callbackParams = try await server.waitForCallback()
      await server.stop()

      if let err = callbackParams["error"] {
        throw GoogleOAuthError.invalidCallback(err)
      }
      guard callbackParams["state"] == state else {
        throw GoogleOAuthError.invalidCallback("OAuth state mismatch.")
      }
      guard let code = callbackParams["code"], !code.isEmpty else {
        throw GoogleOAuthError.invalidCallback("Missing authorization code.")
      }

      let tokens = try await exchangeAuthorizationCode(
        code: code,
        codeVerifier: verifier,
        redirectURI: redirectURI,
        clientID: cleanClientID
      )
      try persistTokens(tokens)

      let email = try await fetchUserEmail(accessToken: tokens.accessToken)
      return (email, tokens)
    }
  #endif

  // MARK: - Token Exchange & Refresh

  private func exchangeAuthorizationCode(
    code: String,
    codeVerifier: String,
    redirectURI: String,
    clientID: String
  ) async throws -> GoogleOAuthTokens {
    var bodyParams: [String: String] = [
      "code": code,
      "client_id": clientID,
      "code_verifier": codeVerifier,
      "redirect_uri": redirectURI,
      "grant_type": "authorization_code",
    ]
    if let secret = try loadClientSecret(), !secret.isEmpty {
      bodyParams["client_secret"] = secret
    }

    let response = try await postForm(
      url: URL(string: "https://oauth2.googleapis.com/token")!,
      params: bodyParams
    )

    guard let refreshToken = response.refreshToken, !refreshToken.isEmpty else {
      throw GoogleOAuthError.tokenExchangeFailed(
        200, "Google did not return a refresh_token. Revoke existing app access and try again.")
    }

    return GoogleOAuthTokens(
      accessToken: response.accessToken,
      refreshToken: refreshToken,
      expiresAt: Date().addingTimeInterval(TimeInterval(response.expiresIn)),
      scope: response.scope ?? Self.requiredScopes.joined(separator: " "),
      tokenType: response.tokenType ?? "Bearer"
    )
  }

  private func refreshAccessToken(
    refreshToken: String,
    clientID: String,
    existingScope: String
  ) async throws -> GoogleOAuthTokens {
    var bodyParams: [String: String] = [
      "refresh_token": refreshToken,
      "client_id": clientID,
      "grant_type": "refresh_token",
    ]
    if let secret = try loadClientSecret(), !secret.isEmpty {
      bodyParams["client_secret"] = secret
    }

    let response = try await postForm(
      url: URL(string: "https://oauth2.googleapis.com/token")!,
      params: bodyParams
    )

    return GoogleOAuthTokens(
      accessToken: response.accessToken,
      refreshToken: response.refreshToken ?? refreshToken,
      expiresAt: Date().addingTimeInterval(TimeInterval(response.expiresIn)),
      scope: response.scope ?? existingScope,
      tokenType: response.tokenType ?? "Bearer"
    )
  }

  private struct TokenResponse: Decodable {
    let accessToken: String
    let expiresIn: Int
    let refreshToken: String?
    let scope: String?
    let tokenType: String?

    enum CodingKeys: String, CodingKey {
      case accessToken = "access_token"
      case expiresIn = "expires_in"
      case refreshToken = "refresh_token"
      case scope
      case tokenType = "token_type"
    }
  }

  private func postForm(url: URL, params: [String: String]) async throws -> TokenResponse {
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    let bodyString = params.map { key, value in
      "\(Self.formEncode(key))=\(Self.formEncode(value))"
    }.joined(separator: "&")
    request.httpBody = Data(bodyString.utf8)

    let (data, response) = try await session.data(for: request)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard (200..<300).contains(status) else {
      let text = String(data: data, encoding: .utf8) ?? ""
      throw GoogleOAuthError.tokenExchangeFailed(status, text)
    }
    return try JSONDecoder().decode(TokenResponse.self, from: data)
  }

  private func fetchUserEmail(accessToken: String) async throws -> String {
    var request = URLRequest(url: URL(string: "https://www.googleapis.com/oauth2/v2/userinfo")!)
    request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
    let (data, response) = try await session.data(for: request)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard (200..<300).contains(status) else {
      return ""
    }
    struct UserInfo: Decodable { let email: String? }
    return (try? JSONDecoder().decode(UserInfo.self, from: data).email) ?? ""
  }

  private func persistTokens(_ tokens: GoogleOAuthTokens) throws {
    let data = try JSONEncoder().encode(tokens)
    try secretStore.saveSecret(data, account: Self.tokensAccountKey)
    cachedTokens = tokens
  }

  // MARK: - PKCE Helpers

  public static func generateCodeVerifier() -> String {
    generateRandomBase64URL(byteCount: 32)
  }

  public static func codeChallenge(for verifier: String) -> String {
    let digest = SHA256.hash(data: Data(verifier.utf8))
    return Data(digest).base64URLEncodedString()
  }

  private static func generateRandomBase64URL(byteCount: Int) -> String {
    var bytes = [UInt8](repeating: 0, count: byteCount)
    for i in 0..<byteCount {
      bytes[i] = UInt8.random(in: 0...255)
    }
    return Data(bytes).base64URLEncodedString()
  }

  private static func formEncode(_ value: String) -> String {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
  }
}

extension Data {
  public func base64URLEncodedString() -> String {
    self.base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }
}

#if os(macOS)
  /// Ephemeral localhost HTTP listener for receiving a single Google OAuth2 redirect callback.
  private actor OAuthLoopbackServer {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.imsg-relay.oauth-loopback")
    private var continuation: CheckedContinuation<[String: String], Error>?
    private var receivedParams: [String: String]?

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
      if let receivedParams {
        return receivedParams
      }
      return try await withCheckedThrowingContinuation { cont in
        self.continuation = cont
      }
    }

    func stop() {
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
        let firstLine = rawRequest.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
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
          <html><head><meta charset="utf-8"><title>iMsg Relay Connected</title>
          <style>body{font-family:-apple-system,system-ui,sans-serif;padding:48px;text-align:center;color:#1d1d1f;}
          h1{font-size:22px;margin-bottom:8px;}p{color:#6e6e73;}</style></head>
          <body><h1>Google Account Connected</h1>
          <p>You can close this tab and return to iMsg Relay.</p></body></html>
          """
        let response =
          "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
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
