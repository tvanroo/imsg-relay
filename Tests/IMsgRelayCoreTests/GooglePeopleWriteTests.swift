import Foundation
import Testing

@testable import IMsgRelayCore

private final class PeopleFixtureProtocol: URLProtocol, @unchecked Sendable {
  override class func canInit(with request: URLRequest) -> Bool { true }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  private func body() throws -> Data {
    if let data = request.httpBody { return data }
    guard let stream = request.httpBodyStream else { throw URLError(.cannotDecodeContentData) }
    stream.open()
    defer { stream.close() }
    var buffer = [UInt8](repeating: 0, count: 4096)
    var data = Data()
    while true {
      let length = stream.read(&buffer, maxLength: 4096)
      if length == 0 { return data }
      guard length > 0 else { throw URLError(.cannotDecodeContentData) }
      data.append(contentsOf: buffer.prefix(length))
    }
  }

  private func responseBody(_ url: URL) throws -> Data {
    if url.path == "/oauth2/v2/userinfo" {
      return Data(#"{"email":"fixture@example.invalid","verified_email":true}"#.utf8)
    }
    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    guard items.contains(URLQueryItem(name: "sources", value: "READ_SOURCE_TYPE_CONTACT")),
      items.contains(
        URLQueryItem(name: "personFields", value: "metadata,names,emailAddresses,phoneNumbers")),
      request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic"
    else { throw URLError(.badURL) }
    let source = ["id": "123", "type": "CONTACT", "etag": "version-1"]
    let phone = ["value": "+12025550101", "type": "mobile"]
    let email = ["value": "test@example.invalid", "type": "School", "displayName": "Fixture"]
    let alias = ["value": "2025550101@imessage.local", "type": "iMessage"]
    let newEmail = ["value": "new@example.invalid"]
    let newPhone = ["value": "+12025550102"]
    var record: [String: Any] = [
      "resourceName": "people/fixture", "etag": "person-etag", "metadata": ["sources": [source]],
      "phoneNumbers": [phone], "emailAddresses": [email, alias],
    ]
    if url.path == "/v1/people/me/connections" {
      var missing = record
      missing.removeValue(forKey: "metadata")
      var ambiguous = record
      ambiguous["metadata"] = ["sources": [source, source]]
      var truncated = record
      truncated["phoneNumbers"] = Array(repeating: phone, count: 100)
      return try JSONSerialization.data(withJSONObject: [
        "connections": [record, missing, ambiguous, truncated]
      ])
    }
    guard request.httpMethod == "PATCH", url.path == "/v1/people/fixture:updateContact",
      let patch = try JSONSerialization.jsonObject(with: body()) as? [String: Any],
      let metadata = patch["metadata"] as? [String: [[String: String]]],
      let emails = patch["emailAddresses"] as? [[String: String]]
    else { throw URLError(.badServerResponse) }
    let mask = items.first { $0.name == "updatePersonFields" }?.value
    var next = source
    next["etag"] = "version-2"
    switch mask {
    case "phoneNumbers,emailAddresses":
      guard metadata["sources"] == [source],
        emails == [email, alias, newEmail],
        patch["phoneNumbers"] as? [[String: String]] == [phone, newPhone]
      else { throw URLError(.badServerResponse) }
    case "emailAddresses":
      guard metadata["sources"] == [next],
        emails == [email, newEmail], patch["phoneNumbers"] == nil
      else { throw URLError(.badServerResponse) }
    default:
      throw URLError(.badServerResponse)
    }
    record["metadata"] = ["sources": [next]]
    record["phoneNumbers"] = [phone, newPhone]
    record["emailAddresses"] = emails
    return try JSONSerialization.data(withJSONObject: record)
  }

  override func startLoading() {
    do {
      guard let url = request.url,
        let response = HTTPURLResponse(
          url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
      else { throw URLError(.badURL) }
      let data = try responseBody(url)
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: data)
      client?.urlProtocolDidFinishLoading(self)
    } catch {
      client?.urlProtocol(self, didFailWithError: error)
    }
  }

  override func stopLoading() {}
}

@Suite("Google contact writes")
struct GooglePeopleWriteTests {
  private func people() async throws -> LivePeopleClient {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [PeopleFixtureProtocol.self]
    let session = URLSession(configuration: configuration)
    let oauth = GoogleOAuthClient(
      namespace: "fixture", expectedEmail: "fixture@example.invalid", messages: false,
      contacts: true,
      secretStore: InMemorySecretStore(), session: session)
    let grant = GoogleOAuthTokens(
      accessToken: "synthetic", refreshToken: "synthetic", expiresAt: .distantFuture,
      scope: GoogleOAuthClient.destinationScopes(messages: false, contacts: true).joined(
        separator: " "))
    _ = try await oauth.acceptGrant(grant, clientID: "test")
    return LivePeopleClient(oauth: oauth, session: session)
  }

  @Test("Append and alias cleanup preserve labels and use successive contact source versions")
  func preservesLabels() async throws {
    let client = try await people()
    let contacts = try await client.listConnections(clientID: "test")
    let initial = try #require(contacts.first)
    let updated = try await client.appendContactValues(
      person: initial, newPhones: ["+12025550102"], newEmails: ["new@example.invalid"],
      clientID: "test")
    #expect(updated.phones == ["+12025550101", "+12025550102"])
    let cleaned = try await client.removeSyntheticAliases(
      person: updated, aliasesToRemove: ["2025550101@imessage.local"], clientID: "test")
    #expect(cleaned.emails == ["test@example.invalid", "new@example.invalid"])
  }

  @Test("Never rewrite arrays without complete, unambiguous contact data")
  func unsafeUpdates() async throws {
    let client = try await people()
    let contacts = try await client.listConnections(clientID: "test")
    #expect(contacts.count == 4)
    for contact in contacts.dropFirst() {
      await #expect(throws: PeopleClientError.self) {
        _ = try await client.appendContactValues(
          person: contact, newPhones: ["+12025550102"], newEmails: [], clientID: "test")
      }
    }
  }

  @Test("Revocation immediately discards cached Apple contact data")
  func revokedContacts() {
    let handle = "person@example.invalid"
    let cached = ResolvedContactCard(
      fullName: "Synthetic", emails: [handle], phones: ["+12025550101"],
      rawHandle: handle, normalizedHandle: handle)
    let directory = AppleContactsDirectory(cachedCards: [handle: cached], authorized: { false })
    let resolved = directory.resolve(handle: handle)
    #expect(resolved.fullName == nil)
    #expect(resolved.phones.isEmpty)
    #expect(directory.indexedHandleCount == 0)
  }
}
