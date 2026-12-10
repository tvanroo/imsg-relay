import Foundation

public struct GooglePersonRecord: Sendable, Equatable {
  public let resourceName: String
  public let etag: String
  public let displayName: String?
  public let emails: [String]
  public let phones: [String]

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

  public var errorDescription: String? {
    switch self {
    case .httpError(let status, let body):
      return "Google People API error (HTTP \(status)): \(body)"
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

  public func listConnections(clientID: String) async throws -> [GooglePersonRecord] {
    let token = try await oauth.validAccessToken(clientID: clientID)
    var results: [GooglePersonRecord] = []
    var nextPageToken: String? = nil

    repeat {
      var components = URLComponents(
        string: "https://people.googleapis.com/v1/people/me/connections")!
      var queryItems = [
        URLQueryItem(name: "personFields", value: "names,emailAddresses,phoneNumbers"),
        URLQueryItem(name: "pageSize", value: "1000"),
      ]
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
    let token = try await oauth.validAccessToken(clientID: clientID)

    var fields: [String] = []
    var payload: [String: Any] = ["etag": person.etag]

    if !newPhones.isEmpty {
      fields.append("phoneNumbers")
      let combinedPhones = person.phones + newPhones
      payload["phoneNumbers"] = combinedPhones.map { ["value": $0] }
    }
    if !newEmails.isEmpty {
      fields.append("emailAddresses")
      let combinedEmails = person.emails + newEmails
      payload["emailAddresses"] = combinedEmails.map { email -> [String: String] in
        if email.lowercased().hasSuffix("@imessage.local") {
          return ["value": email, "type": "iMessage"]
        }
        return ["value": email]
      }
    }

    var components = URLComponents(
      string: "https://people.googleapis.com/v1/\(person.resourceName):updateContact")!
    components.queryItems = [
      URLQueryItem(name: "updatePersonFields", value: fields.joined(separator: ","))
    ]

    var request = URLRequest(url: components.url!)
    request.httpMethod = "PATCH"
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONSerialization.data(withJSONObject: payload)

    let data = try await send(request: request)
    let updated = try JSONDecoder().decode(PersonDTO.self, from: data)
    return updated.toRecord()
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
    let remainingEmails = person.emails.filter {
      !removeSet.contains($0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }
    let token = try await oauth.validAccessToken(clientID: clientID)
    var components = URLComponents(
      string: "https://people.googleapis.com/v1/\(person.resourceName):updateContact")!
    components.queryItems = [
      URLQueryItem(name: "updatePersonFields", value: "emailAddresses")
    ]
    let payload: [String: Any] = [
      "etag": person.etag,
      "emailAddresses": remainingEmails.map { ["value": $0] },
    ]
    var request = URLRequest(url: components.url!)
    request.httpMethod = "PATCH"
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONSerialization.data(withJSONObject: payload)

    let data = try await send(request: request)
    let updated = try JSONDecoder().decode(PersonDTO.self, from: data)
    return updated.toRecord()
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
    var request = URLRequest(
      url: URL(string: "https://people.googleapis.com/v1/people:createContact")!)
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
    struct ValueDTO: Decodable { let value: String? }

    let resourceName: String
    let etag: String?
    let names: [NameDTO]?
    let emailAddresses: [ValueDTO]?
    let phoneNumbers: [ValueDTO]?

    func toRecord() -> GooglePersonRecord {
      GooglePersonRecord(
        resourceName: resourceName,
        etag: etag ?? "",
        displayName: names?.first?.displayName,
        emails: (emailAddresses ?? []).compactMap(\.value),
        phones: (phoneNumbers ?? []).compactMap(\.value)
      )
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
