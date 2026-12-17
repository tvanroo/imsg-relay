import Foundation

public struct GmailImportResult: Sendable, Equatable {
  public let messageID: String
  public let threadID: String

  public init(messageID: String, threadID: String) {
    self.messageID = messageID
    self.threadID = threadID
  }
}

public protocol GmailAPIClient: Sendable {
  func ensureLabels(names: [String], clientID: String) async throws -> [String: String]
  func importMessage(
    rawMime: Data,
    labelIDs: [String],
    threadID: String?,
    clientID: String
  ) async throws -> GmailImportResult
}

public enum GmailClientError: Error, LocalizedError, Sendable {
  case httpError(Int, String)
  case invalidResponse
  case decodingError(endpoint: String, detail: String, body: String)

  public var errorDescription: String? {
    switch self {
    case .httpError(let status, let body):
      return "Gmail API error (HTTP \(status)): \(body)"
    case .invalidResponse:
      return "Unexpected response from Gmail API."
    case .decodingError(let endpoint, let detail, let body):
      return "Gmail API decode error at \(endpoint): \(detail) — body: \(String(body.prefix(300)))"
    }
  }
}

public actor LiveGmailClient: GmailAPIClient {
  private let oauth: GoogleOAuthClient
  private let session: URLSession
  private let expectedMailbox: String?
  private let beforeMetadata: (@Sendable () async throws -> Void)?
  private let beforeInsert: (@Sendable () async throws -> Void)?
  private var labelCache: [String: String] = [:]

  public init(
    oauth: GoogleOAuthClient, session: URLSession = .shared,
    expectedMailbox: String? = nil,
    beforeMetadata: (@Sendable () async throws -> Void)? = nil,
    beforeInsert: (@Sendable () async throws -> Void)? = nil
  ) {
    self.expectedMailbox = expectedMailbox
    self.beforeMetadata = beforeMetadata
    self.beforeInsert = beforeInsert
    self.oauth = oauth
    self.session = session
  }

  private func verifiedToken(clientID: String) async throws -> String {
    let token = try await oauth.validAccessToken(clientID: clientID)
    if let expectedMailbox {
      let actual = try await oauth.fetchUserEmail(accessToken: token)
      guard
        GoogleDestinationsStore.mailboxKey(actual)
          == GoogleDestinationsStore.mailboxKey(expectedMailbox)
      else { throw GoogleOAuthError.destinationMismatch }
    }
    return token
  }

  public func ensureLabels(names: [String], clientID: String) async throws -> [String: String] {
    let unique = Array(
      Set(names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
    ).sorted { $0.count < $1.count }
    let missingFromCache = unique.filter { labelCache[$0] == nil }
    if !missingFromCache.isEmpty {
      let token = try await verifiedToken(clientID: clientID)
      try await refreshLabelCache(accessToken: token)

      for name in unique where labelCache[name] == nil {
        let createdID = try await createLabel(name: name, accessToken: token)
        labelCache[name] = createdID
      }
    }
    var result: [String: String] = [:]
    for name in unique {
      if let id = labelCache[name] {
        result[name] = id
      }
    }
    return result
  }

  public func importMessage(
    rawMime: Data,
    labelIDs: [String],
    threadID: String?,
    clientID: String
  ) async throws -> GmailImportResult {
    let token = try await verifiedToken(clientID: clientID)
    // Use `messages/insert` (not `messages/import`) because `messages/insert` explicitly supports
    // `threadId` for strict per-chat threading, respects `internalDateSource=dateHeader`,
    // and bypasses Gmail spam/filter rules.
    let url = URL(
      string:
        "https://gmail.googleapis.com/upload/gmail/v1/users/me/messages?uploadType=multipart&internalDateSource=dateHeader"
    )!

    let boundary = "imsg-upload-\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
    var metadata: [String: Any] = ["labelIds": labelIDs]
    if let threadID, !threadID.isEmpty {
      metadata["threadId"] = threadID
    }
    let metadataJSON = try JSONSerialization.data(withJSONObject: metadata, options: [])

    var body = Data()
    body.append(Data("--\(boundary)\r\n".utf8))
    body.append(Data("Content-Type: application/json; charset=UTF-8\r\n\r\n".utf8))
    body.append(metadataJSON)
    body.append(Data("\r\n--\(boundary)\r\n".utf8))
    body.append(Data("Content-Type: message/rfc822\r\n\r\n".utf8))
    body.append(rawMime)
    body.append(Data("\r\n--\(boundary)--\r\n".utf8))

    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.setValue("multipart/related; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
    request.httpBody = body

    // A protected insert has a durable receipt before sending and cannot be replayed
    // on a 5xx or other ambiguous response.
    try await beforeInsert?()
    let data = try await sendWithRetry(request: request, maxAttempts: beforeInsert == nil ? 4 : 1)
    struct ImportResponse: Decodable {
      let id: String
      let threadId: String?
    }
    do {
      let decoded = try JSONDecoder().decode(ImportResponse.self, from: data)
      return GmailImportResult(
        messageID: decoded.id,
        threadID: decoded.threadId ?? threadID ?? decoded.id
      )
    } catch {
      throw GmailClientError.decodingError(
        endpoint: "messages/import",
        detail: String(describing: error),
        body: String(data: data, encoding: .utf8) ?? ""
      )
    }
  }

  // MARK: - Private Helpers

  private func refreshLabelCache(accessToken: String) async throws {
    var request = URLRequest(
      url: URL(string: "https://gmail.googleapis.com/gmail/v1/users/me/labels")!)
    request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
    let data = try await sendWithRetry(request: request)
    struct LabelsList: Decodable {
      struct Label: Decodable {
        let id: String?
        let name: String?
      }
      let labels: [Label]?
    }
    do {
      let list = try JSONDecoder().decode(LabelsList.self, from: data)
      for label in list.labels ?? [] {
        if let id = label.id, let name = label.name, !name.isEmpty {
          labelCache[name] = id
        }
      }
    } catch {
      throw GmailClientError.decodingError(
        endpoint: "labels.list",
        detail: String(describing: error),
        body: String(data: data, encoding: .utf8) ?? ""
      )
    }
  }

  private func createLabel(name: String, accessToken: String) async throws -> String {
    var request = URLRequest(
      url: URL(string: "https://gmail.googleapis.com/gmail/v1/users/me/labels")!)
    request.httpMethod = "POST"
    request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    let payload: [String: Any] = [
      "name": name,
      "labelListVisibility": "labelShow",
      "messageListVisibility": "show",
    ]
    request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [])
    let data = try await sendWithRetry(request: request, beforeAttempt: beforeMetadata)
    struct Created: Decodable { let id: String }
    do {
      return try JSONDecoder().decode(Created.self, from: data).id
    } catch {
      throw GmailClientError.decodingError(
        endpoint: "labels.create(\(name))",
        detail: String(describing: error),
        body: String(data: data, encoding: .utf8) ?? ""
      )
    }
  }

  private func sendWithRetry(
    request: URLRequest, maxAttempts: Int = 4,
    beforeAttempt: (@Sendable () async throws -> Void)? = nil
  ) async throws -> Data {
    var attempt = 0
    var delaySeconds: UInt64 = 1
    while true {
      attempt += 1
      try Task.checkCancellation()
      try await beforeAttempt?()
      let (data, response) = try await session.data(for: request)
      guard let http = response as? HTTPURLResponse else {
        throw GmailClientError.invalidResponse
      }
      if (200..<300).contains(http.statusCode) {
        return data
      }
      let retryable = http.statusCode == 429 || (500..<600).contains(http.statusCode)
      if retryable && attempt < maxAttempts {
        try await Task.sleep(nanoseconds: delaySeconds * 1_000_000_000)
        delaySeconds = min(delaySeconds * 2, 16)
        continue
      }
      let bodyText = String(data: data, encoding: .utf8) ?? ""
      throw GmailClientError.httpError(http.statusCode, bodyText)
    }
  }
}
