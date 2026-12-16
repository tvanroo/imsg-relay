import Foundation

// Contact update masks replace entire arrays. Preserve the writable metadata
// and exact source version from this account's read, including custom labels.
private struct GoogleContactValue: Codable, Sendable, Equatable {
  let value: String
  let type: String?
  let displayName: String?

  init(_ value: String, type: String? = nil) {
    self.value = value
    self.type = type
    self.displayName = nil
  }

  static func email(_ value: String) -> Self {
    Self(value, type: value.lowercased().hasSuffix("@imessage.local") ? "iMessage" : nil)
  }
}

private struct GoogleContactSource: Decodable, Sendable, Equatable {
  let type: String
  let id: String?
  let etag: String?
}

private struct GoogleContactSnapshot: Sendable, Equatable {
  let sources: [GoogleContactSource]
  let emails: [GoogleContactValue]
  let phones: [GoogleContactValue]
}

public struct GooglePersonRecord: Sendable, Equatable {
  public let resourceName: String
  public let etag: String
  public let displayName: String?
  public let emails: [String]
  public let phones: [String]
  fileprivate var snapshot: GoogleContactSnapshot?

  public init(
    resourceName: String,
    etag: String,
    displayName: String?,
    emails: [String],
    phones: [String]
  ) {
    self.resourceName = resourceName
    self.etag = etag
    self.displayName = displayName
    self.emails = emails
    self.phones = phones
  }
}

public protocol PeopleAPIClient: Sendable {
  func listConnections(clientID: String) async throws -> [GooglePersonRecord]
  func ensureContactGroup(name: String, clientID: String) async throws -> String
  func appendContactValues(
    person: GooglePersonRecord,
    newPhones: [String],
    newEmails: [String],
    clientID: String
  ) async throws -> GooglePersonRecord
  func removeSyntheticAliases(
    person: GooglePersonRecord,
    aliasesToRemove: [String],
    clientID: String
  ) async throws -> GooglePersonRecord
  func createContact(
    givenName: String?,
    familyName: String?,
    fullName: String,
    phones: [String],
    emails: [String],
    groupResourceName: String?,
    clientID: String
  ) async throws -> GooglePersonRecord
}

public enum PeopleClientError: Error, LocalizedError, Sendable {
  case httpError(Int, String)
  case invalidResponse
  case unsafeContactUpdate

  public var errorDescription: String? {
    switch self {
    case .httpError(let status, _):
      return "Google People API error (HTTP \(status)). Refresh contacts and try again."
    case .unsafeContactUpdate:
      return "Could not verify the complete Google contact. No change was made to this contact."
    case .invalidResponse:
      return "Unexpected response from Google People API."
    }
  }
}

public actor LivePeopleClient: PeopleAPIClient {
  private let oauth: GoogleOAuthClient
  private let session: URLSession

  public init(oauth: GoogleOAuthClient, session: URLSession = .shared) {
    self.oauth = oauth
    self.session = session
  }

  // Do not fold directory/profile values into a writable Google contact.
  private static let contactFields = [
    URLQueryItem(name: "personFields", value: "metadata,names,emailAddresses,phoneNumbers"),
    URLQueryItem(name: "sources", value: "READ_SOURCE_TYPE_CONTACT"),
  ]

  public func listConnections(clientID: String) async throws -> [GooglePersonRecord] {
    let token = try await oauth.validAccessToken(clientID: clientID)
    var results: [GooglePersonRecord] = []
    var nextPageToken: String? = nil

    repeat {
      var components = URLComponents(
        string: "https://people.googleapis.com/v1/people/me/connections")!
      var queryItems = Self.contactFields + [URLQueryItem(name: "pageSize", value: "1000")]
      if let nextPageToken {
        queryItems.append(URLQueryItem(name: "pageToken", value: nextPageToken))
      }
      components.queryItems = queryItems

      var request = URLRequest(url: components.url!)
      request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
      let data = try await send(request: request)
      let decoded = try JSONDecoder().decode(ConnectionsResponse.self, from: data)
      for person in decoded.connections ?? [] {
        results.append(person.toRecord())
      }
      nextPageToken = decoded.nextPageToken
    } while nextPageToken != nil

    return results
  }

  public func ensureContactGroup(name: String, clientID: String) async throws -> String {
    let token = try await oauth.validAccessToken(clientID: clientID)
    var listReq = URLRequest(
      url: URL(string: "https://people.googleapis.com/v1/contactGroups?pageSize=200")!)
    listReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    let listData = try await send(request: listReq)
    let listResp = try JSONDecoder().decode(ContactGroupsListResponse.self, from: listData)
    if let existing = (listResp.contactGroups ?? []).first(where: {
      $0.name.caseInsensitiveCompare(name) == .orderedSame
    }) {
      return existing.resourceName
    }

    var createReq = URLRequest(
      url: URL(string: "https://people.googleapis.com/v1/contactGroups")!)
    createReq.httpMethod = "POST"
    createReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    createReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
    let body: [String: Any] = ["contactGroup": ["name": name]]
    createReq.httpBody = try JSONSerialization.data(withJSONObject: body)
    let createData = try await send(request: createReq)
    let created = try JSONDecoder().decode(ContactGroupDTO.self, from: createData)
    return created.resourceName
  }

  public func appendContactValues(
    person: GooglePersonRecord,
    newPhones: [String],
    newEmails: [String],
    clientID: String
  ) async throws -> GooglePersonRecord {
    guard !newEmails.isEmpty || !newPhones.isEmpty else { return person }
    guard let snapshot = person.snapshot else { throw PeopleClientError.unsafeContactUpdate }
    return try await updateContact(
      person, clientID: clientID,
      phones: newPhones.isEmpty ? nil : snapshot.phones + newPhones.map { GoogleContactValue($0) },
      emails: newEmails.isEmpty ? nil : snapshot.emails + newEmails.map(GoogleContactValue.email))
  }

  public func removeSyntheticAliases(
    person: GooglePersonRecord,
    aliasesToRemove: [String],
    clientID: String
  ) async throws -> GooglePersonRecord {
    let removeSet = Set(
      aliasesToRemove
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        .filter { $0.hasSuffix("@imessage.local") }
    )
    guard !removeSet.isEmpty else { return person }
    guard let snapshot = person.snapshot else { throw PeopleClientError.unsafeContactUpdate }
    let remaining = snapshot.emails.filter {
      !removeSet.contains($0.value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }
    guard remaining.count != snapshot.emails.count else { return person }
    return try await updateContact(person, clientID: clientID, phones: nil, emails: remaining)
  }

  private func updateContact(
    _ person: GooglePersonRecord, clientID: String,
    phones: [GoogleContactValue]?, emails: [GoogleContactValue]?
  ) async throws -> GooglePersonRecord {
    // people.connections.list truncates at 100 values per field. A masked
    // replacement from an incomplete or ambiguous snapshot can lose data.
    guard let snapshot = person.snapshot, snapshot.sources.count == 1,
      let source = snapshot.sources.first, source.type == "CONTACT",
      let id = source.id, !id.isEmpty, let etag = source.etag, !etag.isEmpty,
      phones == nil || snapshot.phones.count < 100,
      emails == nil || snapshot.emails.count < 100
    else { throw PeopleClientError.unsafeContactUpdate }

    var fields: [String] = []
    if phones != nil { fields.append("phoneNumbers") }
    if emails != nil { fields.append("emailAddresses") }
    var components = URLComponents(
      string: "https://people.googleapis.com/v1/\(person.resourceName):updateContact")!
    components.queryItems =
      Self.contactFields + [
        URLQueryItem(name: "updatePersonFields", value: fields.joined(separator: ","))
      ]
    struct Update: Encodable {
      let metadata: [String: [[String: String]]]
      let phoneNumbers: [GoogleContactValue]?
      let emailAddresses: [GoogleContactValue]?
    }
    let payload = Update(
      metadata: ["sources": [["type": "CONTACT", "id": id, "etag": etag]]],
      phoneNumbers: phones, emailAddresses: emails)
    let token = try await oauth.validAccessToken(clientID: clientID)
    var request = URLRequest(url: components.url!)
    request.httpMethod = "PATCH"
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONEncoder().encode(payload)
    try Task.checkCancellation()
    let data = try await send(request: request)
    return try JSONDecoder().decode(PersonDTO.self, from: data).toRecord()
  }

  public func createContact(
    givenName: String?,
    familyName: String?,
    fullName: String,
    phones: [String],
    emails: [String],
    groupResourceName: String?,
    clientID: String
  ) async throws -> GooglePersonRecord {
    let token = try await oauth.validAccessToken(clientID: clientID)
    var components = URLComponents(string: "https://people.googleapis.com/v1/people:createContact")!
    components.queryItems = Self.contactFields
    var request = URLRequest(url: components.url!)
    request.httpMethod = "POST"
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")

    var nameDict: [String: String] = [:]
    if let givenName, !givenName.isEmpty {
      nameDict["givenName"] = givenName
      if let familyName, !familyName.isEmpty {
        nameDict["familyName"] = familyName
      }
    } else {
      nameDict["givenName"] = fullName
    }

    var payload: [String: Any] = [
      "names": [nameDict]
    ]
    if !phones.isEmpty {
      payload["phoneNumbers"] = phones.map { ["value": $0] }
    }
    if !emails.isEmpty {
      payload["emailAddresses"] = emails.map { email -> [String: String] in
        if email.lowercased().hasSuffix("@imessage.local") {
          return ["value": email, "type": "iMessage"]
        }
        return ["value": email]
      }
    }
    if let groupResourceName, !groupResourceName.isEmpty {
      payload["memberships"] = [
        ["contactGroupMembership": ["contactGroupResourceName": groupResourceName]]
      ]
    }

    request.httpBody = try JSONSerialization.data(withJSONObject: payload)
    let data = try await send(request: request)
    let created = try JSONDecoder().decode(PersonDTO.self, from: data)
    return created.toRecord()
  }

  // MARK: - DTOs

  private struct ConnectionsResponse: Decodable {
    let connections: [PersonDTO]?
    let nextPageToken: String?
  }

  private struct PersonDTO: Decodable {
    struct NameDTO: Decodable { let displayName: String? }
    struct Metadata: Decodable { let sources: [GoogleContactSource]? }
    let metadata: Metadata?

    let resourceName: String
    let etag: String?
    let names: [NameDTO]?
    let emailAddresses: [GoogleContactValue]?
    let phoneNumbers: [GoogleContactValue]?

    func toRecord() -> GooglePersonRecord {
      var record = GooglePersonRecord(
        resourceName: resourceName,
        etag: etag ?? "",
        displayName: names?.first?.displayName,
        emails: (emailAddresses ?? []).map(\.value),
        phones: (phoneNumbers ?? []).map(\.value)
      )
      record.snapshot = GoogleContactSnapshot(
        sources: metadata?.sources ?? [], emails: emailAddresses ?? [], phones: phoneNumbers ?? [])
      return record
    }
  }

  private struct ContactGroupsListResponse: Decodable {
    let contactGroups: [ContactGroupDTO]?
  }

  private struct ContactGroupDTO: Decodable {
    let resourceName: String
    let name: String
  }

  private func send(request: URLRequest) async throws -> Data {
    let (data, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse else {
      throw PeopleClientError.invalidResponse
    }
    guard (200..<300).contains(http.statusCode) else {
      throw PeopleClientError.httpError(http.statusCode, String(data: data, encoding: .utf8) ?? "")
    }
    return data
  }
}
