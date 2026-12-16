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
  case destinationMismatch
  case clientMismatch
  case missingScopes
  case noSources

  public var errorDescription: String? {
    switch self {
    case .missingClientID:
      return "Google OAuth Client ID is not configured."
    case .notAuthenticated:
      return "Not signed in to Google. Open Messages → Gmail and reconnect the account."
    case .invalidCallback:
      return "Google sign-in could not be verified. Please sign in again."
    case .tokenExchangeFailed(let code, _):
      return
        "Google token exchange failed (HTTP \(code)). Check your OAuth client and sign in again."
    case .listenerFailed:
      return "Could not start the local Google sign-in listener."
    case .cancelled:
      return "Google sign-in cancelled."
    case .destinationMismatch:
      return "Choose the Google account whose primary email matches this destination."
    case .clientMismatch:
      return "The OAuth client changed. Check the client ID and sign in to this destination again."
    case .missingScopes:
      return "Sign in again and grant the permissions needed by the selected sources."
    case .noSources:
      return "Select a source before connecting this Google account."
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

  private struct Destination {
    let namespace: String
    let email: String
    let scopes: [String]
    let reusePrimarySecret: Bool
    let primaryClientID: String?
  }

  // Keep the verified identity and the grant in a single Keychain item.
  // Reassigning a settings record must never redirect an existing grant.
  private struct BoundGrant: Codable {
    let email: String
    let clientID: String
    let tokens: GoogleOAuthTokens
  }

  private struct ClientSecret: Codable {
    let clientID: String
    let secret: String
  }

  private let destination: Destination?
  private var generation = 0

  private var tokensKey: String {
    guard let destination else { return Self.tokensAccountKey }
    return Self.tokensAccountKey + "." + destination.namespace
  }

  private var clientSecretKey: String {
    guard let destination else { return Self.clientSecretAccountKey }
    return Self.clientSecretAccountKey + "." + destination.namespace
  }

  public init(
    secretStore: any SecretStoring = KeychainStore(),
    session: URLSession = .shared
  ) {
    self.secretStore = secretStore
    self.session = session
    self.destination = nil
  }

  public init(
    namespace: String, expectedEmail: String, messages: Bool, contacts: Bool,
    usePrimaryClientSecret: Bool = false, primaryClientID: String? = nil,
    secretStore: any SecretStoring = KeychainStore(),
    session: URLSession = .shared
  ) {
    self.secretStore = secretStore
    self.session = session
    self.destination = Destination(
      namespace: namespace.trimmingCharacters(in: .whitespacesAndNewlines),
      email: Self.normalizedEmail(expectedEmail),
      scopes: Self.destinationScopes(messages: messages, contacts: contacts),
      reusePrimarySecret: usePrimaryClientSecret,
      primaryClientID: primaryClientID?.trimmingCharacters(in: .whitespacesAndNewlines)
    )
  }

  static func destinationScopes(messages: Bool, contacts: Bool) -> [String] {
    var scopes = ["https://www.googleapis.com/auth/userinfo.email"]
    if messages {
      scopes.append("https://www.googleapis.com/auth/gmail.insert")
      scopes.append("https://www.googleapis.com/auth/gmail.labels")
    }
    if contacts { scopes.append("https://www.googleapis.com/auth/contacts") }
    return scopes
  }

  private static func normalizedEmail(_ email: String) -> String {
    email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  }

  private func validateDestination(clientID: String?) throws {
    guard let destination else { return }
    guard !destination.namespace.isEmpty, destination.email.contains("@") else {
      throw GoogleOAuthError.destinationMismatch
    }
    guard destination.scopes.count > 1 else { throw GoogleOAuthError.noSources }
    if destination.reusePrimarySecret, let clientID, destination.primaryClientID != clientID {
      throw GoogleOAuthError.clientMismatch
    }
  }

  private func validateScopes(_ tokens: GoogleOAuthTokens) throws {
    guard let destination else { return }
    let granted = Set(tokens.scope.split(separator: " ").map(String.init))
    guard granted.isSuperset(of: destination.scopes) else { throw GoogleOAuthError.missingScopes }
  }

  // Sharing the primary client is opt-in and strictly bound to its client ID.
  // Never copy the secret into settings or a second Keychain item.
  private func exchangeSecret(clientID: String) throws -> String? {
    guard destination?.reusePrimarySecret == true else {
      return try loadClientSecret(clientID: clientID)
    }
    try validateDestination(clientID: clientID)
    guard let data = try secretStore.loadSecret(account: Self.clientSecretAccountKey) else {
      return nil
    }
    return String(data: data, encoding: .utf8)
  }

  public func saveClientSecret(_ secret: String, clientID: String? = nil) throws {
    guard destination?.reusePrimarySecret != true else { throw GoogleOAuthError.clientMismatch }
    let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
      try secretStore.deleteSecret(account: clientSecretKey)
    } else if destination != nil {
      guard let clientID, !clientID.isEmpty else { throw GoogleOAuthError.missingClientID }
      let item = ClientSecret(clientID: clientID, secret: trimmed)
      try secretStore.saveSecret(JSONEncoder().encode(item), account: clientSecretKey)
    } else {
      try secretStore.saveSecret(Data(trimmed.utf8), account: clientSecretKey)
    }
  }

  public func loadClientSecret(clientID: String? = nil) throws -> String? {
    guard destination?.reusePrimarySecret != true,
      let data = try secretStore.loadSecret(account: clientSecretKey)
    else { return nil }
    guard destination != nil else { return String(data: data, encoding: .utf8) }
    let item = try JSONDecoder().decode(ClientSecret.self, from: data)
    guard item.clientID == clientID else { return nil }
    return item.secret
  }

  public func hasClientSecret(clientID: String? = nil) -> Bool {
    (try? loadClientSecret(clientID: clientID))?.isEmpty == false
  }

  public func removeDestinationCredentials() throws {
    guard let destination, !destination.namespace.isEmpty else {
      throw GoogleOAuthError.destinationMismatch
    }
    try signOut()
    try secretStore.deleteSecret(account: clientSecretKey)
  }

  public func currentTokens(clientID: String? = nil) throws -> GoogleOAuthTokens? {
    // Background delivery must observe a disconnect from the settings actor.
    try validateDestination(clientID: clientID)
    guard let data = try secretStore.loadSecret(account: tokensKey) else { return nil }
    guard let destination else {
      return try JSONDecoder().decode(GoogleOAuthTokens.self, from: data)
    }
    let grant = try JSONDecoder().decode(BoundGrant.self, from: data)
    guard grant.email == destination.email else { throw GoogleOAuthError.destinationMismatch }
    if let clientID, grant.clientID != clientID { throw GoogleOAuthError.clientMismatch }
    try validateScopes(grant.tokens)
    return grant.tokens
  }

  public func isSignedIn(clientID: String? = nil) -> Bool {
    (try? currentTokens(clientID: clientID)) != nil
  }

  public func signOut() throws {
    generation += 1
    try secretStore.deleteSecret(account: tokensKey)
  }

  public func validAccessToken(clientID: String) async throws -> String {
    let clientID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clientID.isEmpty else { throw GoogleOAuthError.missingClientID }
    guard let tokens = try currentTokens(clientID: clientID) else {
      throw GoogleOAuthError.notAuthenticated
    }
    if !tokens.isExpired { return tokens.accessToken }
    let started = generation
    let refreshed = try await refreshAccessToken(
      refreshToken: tokens.refreshToken,
      clientID: clientID,
      existingScope: tokens.scope
    )
    try validateScopes(refreshed)
    if let destination {
      let email = try await fetchUserEmail(accessToken: refreshed.accessToken)
      guard Self.normalizedEmail(email) == destination.email else {
        throw GoogleOAuthError.destinationMismatch
      }
    }
    try Task.checkCancellation()
    guard started == generation, let current = try currentTokens(clientID: clientID) else {
      throw GoogleOAuthError.cancelled
    }
    if current != tokens {
      // Another request may already have refreshed this grant while we waited.
      // Legacy credentials do not encode an ID, so never assume that a
      // replacement primary grant belongs to this in-flight request.
      guard destination != nil, !current.isExpired else { throw GoogleOAuthError.cancelled }
      return current.accessToken
    }
    try persistTokens(refreshed, clientID: clientID)
    return refreshed.accessToken
  }

  #if os(macOS)
    /// Runs an interactive PKCE loopback OAuth flow in the user's default browser.
    /// Returns the authenticated user's email address and persisted tokens.
    public func authorizeInteractive(
      clientID: String,
      clientSecret: String? = nil,
      expectedEmail: String? = nil,
      excludedEmails: [String] = [],
      openURL: (@Sendable (URL) -> Void)? = nil
    ) async throws -> (email: String, tokens: GoogleOAuthTokens) {
      let cleanClientID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !cleanClientID.isEmpty else {
        throw GoogleOAuthError.missingClientID
      }

      try validateDestination(clientID: cleanClientID)
      let provided = clientSecret?.trimmingCharacters(in: .whitespacesAndNewlines)
      let suppliedSecret = provided?.isEmpty == false ? provided : nil
      guard suppliedSecret == nil || destination?.reusePrimarySecret != true else {
        throw GoogleOAuthError.clientMismatch
      }
      generation += 1
      let started = generation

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
        URLQueryItem(
          name: "scope", value: (destination?.scopes ?? Self.requiredScopes).joined(separator: " ")),
        URLQueryItem(name: "code_challenge", value: challenge),
        URLQueryItem(name: "code_challenge_method", value: "S256"),
        URLQueryItem(name: "state", value: state),
        URLQueryItem(name: "access_type", value: "offline"),
        URLQueryItem(name: "prompt", value: "consent select_account"),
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

      let timeout = Task {
        try await Task.sleep(for: .seconds(300))
        await server.stop()
      }
      defer { timeout.cancel() }
      let callbackParams = try await withTaskCancellationHandler {
        try await server.waitForCallback()
      } onCancel: {
        Task { await server.stop() }
      }
      await server.stop()
      try Task.checkCancellation()
      guard started == generation else { throw GoogleOAuthError.cancelled }
      if callbackParams["error"] != nil {
        throw GoogleOAuthError.invalidCallback("Authorization refused")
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
        clientID: cleanClientID,
        suppliedSecret: suppliedSecret
      )
      guard started == generation else { throw GoogleOAuthError.cancelled }
      let email = try await acceptGrant(
        tokens, clientID: cleanClientID, expectedEmail: expectedEmail,
        excludedEmails: excludedEmails, suppliedSecret: suppliedSecret)
      return (email, tokens)
    }
  #endif

  // Check granted scopes and identity before touching either existing credential.
  func acceptGrant(
    _ tokens: GoogleOAuthTokens, clientID: String, expectedEmail: String? = nil,
    excludedEmails: [String] = [], suppliedSecret: String? = nil
  ) async throws -> String {
    let started = generation
    try validateDestination(clientID: clientID)
    try validateScopes(tokens)
    let email = try await fetchUserEmail(accessToken: tokens.accessToken)
    let mailbox = GoogleDestinationsStore.mailboxKey(email)
    if excludedEmails.contains(where: { GoogleDestinationsStore.mailboxKey($0) == mailbox }) {
      throw GoogleDestinationError.duplicateAccount
    }
    let expected = destination?.email ?? expectedEmail.map(Self.normalizedEmail)
    if let expected, !expected.isEmpty, expected != Self.normalizedEmail(email) {
      throw GoogleOAuthError.destinationMismatch
    }
    try Task.checkCancellation()
    guard started == generation else { throw GoogleOAuthError.cancelled }
    if let suppliedSecret { try saveClientSecret(suppliedSecret, clientID: clientID) }
    try persistTokens(tokens, clientID: clientID)
    return email
  }

  // MARK: - Token Exchange & Refresh

  private func exchangeAuthorizationCode(
    code: String,
    codeVerifier: String,
    redirectURI: String,
    clientID: String,
    suppliedSecret: String?
  ) async throws -> GoogleOAuthTokens {
    var bodyParams: [String: String] = [
      "code": code,
      "client_id": clientID,
      "code_verifier": codeVerifier,
      "redirect_uri": redirectURI,
      "grant_type": "authorization_code",
    ]
    if let secret = try suppliedSecret ?? exchangeSecret(clientID: clientID), !secret.isEmpty {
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
      scope: response.scope ?? "",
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
    if let secret = try exchangeSecret(clientID: clientID), !secret.isEmpty {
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
      throw GoogleOAuthError.tokenExchangeFailed(status, "Request rejected")
    }
    return try JSONDecoder().decode(TokenResponse.self, from: data)
  }

  private func fetchUserEmail(accessToken: String) async throws -> String {
    var request = URLRequest(url: URL(string: "https://www.googleapis.com/oauth2/v2/userinfo")!)
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
    let (data, response) = try await session.data(for: request)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    struct UserInfo: Decodable {
      let email: String
      let verifiedEmail: Bool
      enum CodingKeys: String, CodingKey {
        case email
        case verifiedEmail = "verified_email"
      }
    }
    guard (200..<300).contains(status),
      let info = try? JSONDecoder().decode(UserInfo.self, from: data),
      info.verifiedEmail, info.email.contains("@")
    else { throw GoogleOAuthError.destinationMismatch }
    return info.email
  }

  private func persistTokens(_ tokens: GoogleOAuthTokens, clientID: String) throws {
    let data: Data
    if let destination {
      data = try JSONEncoder().encode(
        BoundGrant(email: destination.email, clientID: clientID, tokens: tokens))
    } else {
      data = try JSONEncoder().encode(tokens)
    }
    try secretStore.saveSecret(data, account: tokensKey)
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
