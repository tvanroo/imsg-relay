import Foundation
import Testing

@testable import IMsgRelayCore

/// Exercise the real OAuth insert request path against a local protocol only.
private final class VoicemailInsertProtocol: URLProtocol, @unchecked Sendable {
  private final class Counter: @unchecked Sendable {
    var value = 0
    let lock = NSLock()
    func count() -> Int { lock.withLock { value } }
    func increment() { lock.withLock { value += 1 } }
  }
  private static let counter = Counter()
  private static let creations = Counter()
  static var labelAttempts: Int { creations.count() }
  static var attempts: Int { counter.count() }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}
  override func startLoading() {
    guard let url = request.url else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    let body: String
    var status = 200
    switch (request.httpMethod, url.path) {
    case ("GET", "/oauth2/v2/userinfo"):
      body = #"{"email":"synthetic@example.test","verified_email":true}"#
    case ("GET", "/gmail/v1/users/me/labels"):
      body =
        #"{"labels":[{"id":"voice","name":"Voicemail"},{"id":"custom","name":"Calls/Personal"}]}"#
    case ("POST", "/gmail/v1/users/me/labels"):
      Self.creations.increment()
      status = 503
      body = #"{"error":"Try again"}"#
    case ("POST", "/upload/gmail/v1/users/me/messages"):
      Self.counter.increment()
      status = 503
      body = #"{"error":"Ambiguous insert"}"#
    default:
      Issue.record("Unexpected API request during mailbox insertion")
      client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
      return
    }
    guard
      let response = HTTPURLResponse(
        url: url, statusCode: status, httpVersion: nil, headerFields: nil)
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
}

struct VoicemailGoogleTransportTests {
  @Test func verifiedOAuthInsertDoesNotReplayOnServerError() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [VoicemailInsertProtocol.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    let store = InMemorySecretStore()
    let grant = GoogleOAuthTokens(
      accessToken: "synthetic", refreshToken: "synthetic", expiresAt: .distantFuture,
      scope: GoogleOAuthClient.destinationScopes(messages: true, contacts: false).joined(
        separator: " "))
    try store.saveSecret(JSONEncoder().encode(grant), account: GoogleOAuthClient.tokensAccountKey)
    let oauth = GoogleOAuthClient(secretStore: store, session: session)
    let other = LiveGmailClient(
      oauth: oauth, session: session, expectedMailbox: "other@example.test", beforeInsert: {})
    await #expect(throws: GoogleOAuthError.self) {
      _ = try await other.ensureLabels(names: ["Voicemail"], clientID: "fixture")
    }
    // Listing succeeds. Permission to create a missing label has since changed.
    for permittedAttempts in 0...1 {
      let labels = LiveGmailClient(
        oauth: oauth, session: session, expectedMailbox: "synthetic@example.test",
        beforeMetadata: {
          guard VoicemailInsertProtocol.labelAttempts < permittedAttempts else {
            throw CancellationError()
          }
        },
        beforeInsert: { Issue.record("A label request must never reserve a delivery") })
      await #expect(throws: CancellationError.self) {
        _ = try await labels.ensureLabels(names: ["Missing"], clientID: "fixture")
      }
      #expect(VoicemailInsertProtocol.labelAttempts == permittedAttempts)
    }
    let cancelled = LiveGmailClient(
      oauth: oauth, session: session, expectedMailbox: "synthetic@example.test",
      beforeInsert: { throw CancellationError() })
    await #expect(throws: CancellationError.self) {
      _ = try await cancelled.importMessage(
        rawMime: Data(), labelIDs: ["voice"], threadID: nil, clientID: "fixture")
    }
    #expect(VoicemailInsertProtocol.attempts == 0)
    let client = LiveGmailClient(
      oauth: oauth, session: session, expectedMailbox: "synthetic@example.test", beforeInsert: {})
    let labels = try await client.ensureLabels(names: ["Voicemail"], clientID: "fixture")
    #expect(labels["Voicemail"] == "voice")
    let chosen = try await client.ensureLabels(names: ["Calls/Personal"], clientID: "fixture")
    #expect(chosen == ["Calls/Personal": "custom"])
    await #expect(throws: GmailClientError.self) {
      _ = try await client.importMessage(
        rawMime: Data(), labelIDs: ["voice"], threadID: nil, clientID: "fixture")
    }
    #expect(VoicemailInsertProtocol.attempts == 1)
  }
}

#if canImport(Network)
  private actor SyntheticIMAPChannel: IMAPCommandChannel {
    var tagCounter = 0
    var sent = [Data]()
    var replies = ["A0001 OK", "A0002 OK", "+"]
    var beforeMetadata: (@Sendable () async throws -> Void)?
    func revoke() { beforeMetadata = { throw CancellationError() } }
    func sendRaw(_ data: Data) { sent.append(data) }
    func readLine() throws -> String {
      guard !replies.isEmpty else { throw URLError(.badServerResponse) }
      return replies.removeFirst()
    }
  }

  extension VoicemailGoogleTransportTests {
    @Test func imapRechecksAfterLoginBeforeEnvelopeAndAfterContinuation() async throws {
      let command = "APPEND Voicemail {3}"
      for stage in 1...3 {
        let channel = SyntheticIMAPChannel()
        _ = try await channel.sendCommand("LOGIN synthetic fixture")
        if stage == 1 {
          await channel.revoke()
          await #expect(throws: CancellationError.self) {
            _ = try await channel.sendCommand("CREATE Voicemail")
          }
        } else {
          _ = try await channel.sendCommand("CREATE Voicemail")
          if stage == 2 { await channel.revoke() }
          await #expect(throws: CancellationError.self) {
            _ = try await channel.sendAppendCommand(command, literal: Data("abc".utf8)) {
              #expect(stage == 3)
              throw CancellationError()
            }
          }
        }
        #expect(await channel.sent.count == stage)
      }
    }
  }
#endif
