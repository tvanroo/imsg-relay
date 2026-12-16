import Foundation
import Testing

@testable import IMsgRelayCore

/// The ephemeral session routes every request into this local fixture.
private final class SyntheticGoogleProtocol: URLProtocol, @unchecked Sendable {
  override class func canInit(with request: URLRequest) -> Bool { true }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    let body: String
    switch url.path {
    case "/oauth2/v2/userinfo":
      switch request.value(forHTTPHeaderField: "Authorization") {
      case "Bearer fixture-a":
        body = #"{"email":"one@example.invalid","verified_email":true}"#
      case "Bearer fixture-b":
        body = #"{"email":"two@example.invalid","verified_email":true}"#
      case "Bearer fixture-gmail":
        body = #"{"email":"fixtureuser@gmail.com","verified_email":true}"#
      default:
        body = #"{"email":"one@example.invalid","verified_email":false}"#
      }
    case "/token":
      body = #"{"access_token":"fixture-b","expires_in":3600}"#
    default:
      client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
      return
    }
    guard
      let response = HTTPURLResponse(
        url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

@Suite("Google destination OAuth isolation")
struct GoogleDestinationOAuthTests {
  private let store = InMemorySecretStore()

  private func session() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [SyntheticGoogleProtocol.self]
    return URLSession(configuration: configuration)
  }

  private func client(
    _ namespace: String = "first", email: String = "ONE@example.invalid ",
    messages: Bool = true, contacts: Bool = false, reuse: Bool = false
  ) -> GoogleOAuthClient {
    GoogleOAuthClient(
      namespace: namespace, expectedEmail: email, messages: messages, contacts: contacts,
      usePrimaryClientSecret: reuse, primaryClientID: "primary", secretStore: store,
      session: session())
  }

  private func tokens(
    _ token: String = "fixture-a", expired: Bool = false, messages: Bool = true,
    contacts: Bool = false
  ) -> GoogleOAuthTokens {
    GoogleOAuthTokens(
      accessToken: token, refreshToken: "synthetic",
      expiresAt: expired ? .distantPast : .distantFuture,
      scope: GoogleOAuthClient.destinationScopes(messages: messages, contacts: contacts)
        .joined(separator: " "))
  }

  @Test("Primary grants keep the original keys and encoding. Disconnect affects one destination.")
  func independentGrants() async throws {
    let primary = GoogleOAuthClient(secretStore: store, session: session())
    let first = client()
    let second = client("second", email: "two@example.invalid")
    let legacy = try JSONEncoder().encode(tokens())
    try store.saveSecret(legacy, account: GoogleOAuthClient.tokensAccountKey)
    try await primary.saveClientSecret("primary-fixture")
    _ = try await first.acceptGrant(tokens(), clientID: "a", suppliedSecret: "first-fixture")
    _ = try await second.acceptGrant(
      tokens("fixture-b"), clientID: "b", suppliedSecret: "second-fixture")
    let worker = client()
    #expect(await worker.isSignedIn(clientID: "a"))
    #expect(await first.hasClientSecret(clientID: "a"))
    #expect(!(await first.hasClientSecret(clientID: "b")))
    #expect(!(await worker.isSignedIn(clientID: "b")))
    #expect(!(await client("first", email: "two@example.invalid").isSignedIn()))
    #expect(!(await client(contacts: true).isSignedIn()))
    try await first.removeDestinationCredentials()
    #expect(!(await worker.isSignedIn()))
    #expect(!(await worker.hasClientSecret(clientID: "a")))
    #expect(await second.isSignedIn(clientID: "b"))
    #expect(await second.hasClientSecret(clientID: "b"))
    #expect(await primary.isSignedIn())
    #expect(await primary.hasClientSecret())
    #expect(try store.loadSecret(account: GoogleOAuthClient.tokensAccountKey) == legacy)
  }

  @Test("Wrong identity, unverified identity, and incomplete consent leave prior credentials alone")
  func rejectedGrants() async throws {
    let first = client()
    _ = try await first.acceptGrant(tokens(), clientID: "a", suppliedSecret: "original")
    for denied in [tokens("fixture-b"), tokens("unverified"), tokens(messages: false)] {
      await #expect(throws: GoogleOAuthError.self) {
        _ = try await first.acceptGrant(denied, clientID: "b", suppliedSecret: "replacement")
      }
      #expect(await first.isSignedIn(clientID: "a"))
      #expect(await first.hasClientSecret(clientID: "a"))
    }
    let primary = GoogleOAuthClient(secretStore: store, session: session())
    await #expect(throws: GoogleDestinationError.duplicateAccount) {
      _ = try await primary.acceptGrant(
        tokens("fixture-gmail"), clientID: "a", excludedEmails: ["fixture.user+tag@googlemail.com"])
    }
    #expect(!(await primary.isSignedIn()))
  }

  @Test(
    "An opted-in shared client cannot overwrite or reuse the primary secret with a different ID")
  func explicitReuse() async throws {
    let primary = GoogleOAuthClient(secretStore: store, session: session())
    try await primary.saveClientSecret("original")
    let secondary = client(reuse: true)
    await #expect(throws: GoogleOAuthError.self) {
      _ = try await secondary.acceptGrant(tokens(), clientID: "unrelated")
    }
    await #expect(throws: GoogleOAuthError.self) {
      try await secondary.saveClientSecret("replacement", clientID: "primary")
    }
    _ = try await secondary.acceptGrant(tokens(), clientID: "primary")
    #expect(await secondary.isSignedIn(clientID: "primary"))
    #expect(!(await secondary.hasClientSecret(clientID: "primary")))
    try await secondary.removeDestinationCredentials()
    #expect(await primary.hasClientSecret())
  }

  @Test("A refreshed token for another account is rejected and not persisted")
  func refreshMismatch() async throws {
    let first = client()
    _ = try await first.acceptGrant(tokens(expired: true), clientID: "a")
    await #expect(throws: GoogleOAuthError.self) {
      _ = try await first.validAccessToken(clientID: "a")
    }
    let remainsExpired = try await first.currentTokens()?.isExpired
    #expect(remainsExpired == true)
  }

  @Test("Only selected sources are requested, and provider errors expose no raw body")
  func permissions() async throws {
    let gmail = GoogleOAuthClient.destinationScopes(messages: true, contacts: false)
    #expect(!gmail.contains(where: { $0.hasSuffix("/contacts") || $0.contains("gmail.readonly") }))
    let people = GoogleOAuthClient.destinationScopes(messages: false, contacts: true)
    #expect(!people.contains(where: { $0.contains("gmail.") }))
    #expect(people.contains(where: { $0.hasSuffix("/contacts") }))
    let unconfigured = client(messages: false)
    await #expect(throws: GoogleOAuthError.self) {
      _ = try await unconfigured.acceptGrant(tokens(), clientID: "a")
    }
    for error in [
      GoogleOAuthError.invalidCallback("sensitive"), .tokenExchangeFailed(403, "sensitive"),
      .listenerFailed("sensitive"),
    ] {
      #expect(!error.localizedDescription.contains("sensitive"))
    }
  }
}
