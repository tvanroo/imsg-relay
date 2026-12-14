import CryptoKit
import Foundation

#if os(macOS)
  import Security
#endif

public struct S3Credentials: Codable, Sendable, Equatable {
  public let accessKeyID: String
  public let secretAccessKey: String
  public let sessionToken: String?

  public init(accessKeyID: String, secretAccessKey: String, sessionToken: String? = nil) {
    self.accessKeyID = accessKeyID
    self.secretAccessKey = secretAccessKey
    self.sessionToken = sessionToken
  }
}

public protocol S3CredentialProviding: Sendable {
  func loadCredentials(account: String) throws -> S3Credentials
}

public struct KeychainS3CredentialProvider: S3CredentialProviding {
  public let service: String

  public init(service: String = RelayCorePaths.destinationsKeychainService) {
    self.service = service
  }

  public func loadCredentials(account: String) throws -> S3Credentials {
    guard let data = try DestinationSecretStore(service: service).loadSecret(account: account)
    else {
      throw DestinationError.invalidConfiguration(
        "Missing S3 credentials in Keychain for service '\(service)', account '\(account)'."
      )
    }
    return try JSONDecoder().decode(S3Credentials.self, from: data)
  }
}

public struct StaticS3CredentialProvider: S3CredentialProviding {
  private let credentials: S3Credentials

  public init(_ credentials: S3Credentials) {
    self.credentials = credentials
  }

  public func loadCredentials(account: String) throws -> S3Credentials {
    credentials
  }
}

public struct HTTPResponseData: Sendable {
  public let statusCode: Int
  public let headers: [String: String]
  public let body: Data
  public let finalURL: URL?

  public init(
    statusCode: Int,
    headers: [String: String] = [:],
    body: Data = Data(),
    finalURL: URL? = nil
  ) {
    self.statusCode = statusCode
    self.headers = headers
    self.body = body
    self.finalURL = finalURL
  }
}

public protocol HTTPTransport: Sendable {
  func send(_ request: URLRequest) async throws -> HTTPResponseData
}

private final class SelfSignedTLSDelegate: NSObject, URLSessionDelegate, Sendable {
  func urlSession(
    _ session: URLSession,
    didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
      let trust = challenge.protectionSpace.serverTrust
    {
      completionHandler(.useCredential, URLCredential(trust: trust))
      return
    }
    completionHandler(.performDefaultHandling, nil)
  }
}

public struct URLSessionHTTPTransport: HTTPTransport {
  public let allowSelfSignedTLS: Bool

  public init(allowSelfSignedTLS: Bool = false) {
    self.allowSelfSignedTLS = allowSelfSignedTLS
  }

  public func send(_ request: URLRequest) async throws -> HTTPResponseData {
    let data: Data
    let response: URLResponse
    if allowSelfSignedTLS {
      let delegate = SelfSignedTLSDelegate()
      let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
      defer { session.finishTasksAndInvalidate() }
      (data, response) = try await session.data(for: request)
    } else {
      (data, response) = try await URLSession.shared.data(for: request)
    }
    guard let http = response as? HTTPURLResponse else {
      throw DestinationError.invalidConfiguration("Non-HTTP response from HTTP endpoint")
    }
    var headers: [String: String] = [:]
    for (k, v) in http.allHeaderFields {
      if let ks = k as? String, let vs = v as? String {
        headers[ks.lowercased()] = vs
      }
    }
    return HTTPResponseData(
      statusCode: http.statusCode,
      headers: headers,
      body: data,
      finalURL: http.url
    )
  }
}

/// Common Security framework `OSStatus` constants for generic password Keychain operations.
public enum KeychainStatus {
  public static let success: Int32 = 0
  public static let unimplemented: Int32 = -4
  public static let userCanceled: Int32 = -128
  public static let authFailed: Int32 = -25293
  public static let itemNotFound: Int32 = -25300
  public static let interactionNotAllowed: Int32 = -25308

  public static func isAccessDenied(_ status: Int32) -> Bool {
    status == interactionNotAllowed || status == authFailed || status == userCanceled
  }
}

/// Tri-state presence check so locked/denied Keychain access is never conflated with missing items.
public enum KeychainPresence: Sendable, Equatable {
  case present
  case missing
  case accessDenied(Int32)
}

/// Selects whether `SecItemCopyMatching` should inspect attributes or return secret bytes.
public enum KeychainReturnType: Sendable, Equatable {
  case data
  case attributes
}

/// Abstraction over OS-level Keychain generic password operations for deterministic unit testing.
public protocol KeychainBackend: Sendable {
  var isAvailable: Bool { get }
  func copyMatching(
    service: String,
    account: String,
    returnType: KeychainReturnType
  ) -> (status: Int32, data: Data?)
  func add(service: String, account: String, data: Data) -> Int32
  func update(service: String, account: String, data: Data) -> Int32
  func delete(service: String, account: String) -> Int32
}

extension KeychainBackend {
  public var isAvailable: Bool { true }
}

/// Production `KeychainBackend` backed by macOS Security framework `SecItem*` APIs.
public struct SystemKeychainBackend: KeychainBackend {
  public init() {}

  public var isAvailable: Bool {
    #if os(macOS)
      return true
    #else
      return false
    #endif
  }

  public func copyMatching(
    service: String,
    account: String,
    returnType: KeychainReturnType
  ) -> (status: Int32, data: Data?) {
    #if os(macOS)
      var query = baseQuery(service: service, account: account)
      query[kSecMatchLimit as String] = kSecMatchLimitOne
      switch returnType {
      case .data:
        query[kSecReturnData as String] = true
      case .attributes:
        query[kSecReturnAttributes as String] = true
      }
      var item: CFTypeRef?
      let status = SecItemCopyMatching(query as CFDictionary, &item)
      guard status == errSecSuccess else {
        return (status, nil)
      }
      return (status, returnType == .data ? (item as? Data) : nil)
    #else
      return (KeychainStatus.unimplemented, nil)
    #endif
  }

  public func add(service: String, account: String, data: Data) -> Int32 {
    #if os(macOS)
      var query = baseQuery(service: service, account: account)
      query[kSecValueData as String] = data
      query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
      return SecItemAdd(query as CFDictionary, nil)
    #else
      return KeychainStatus.unimplemented
    #endif
  }

  public func update(service: String, account: String, data: Data) -> Int32 {
    #if os(macOS)
      let query = baseQuery(service: service, account: account)
      let attrs: [String: Any] = [
        kSecValueData as String: data,
        kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
      ]
      return SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
    #else
      return KeychainStatus.unimplemented
    #endif
  }

  public func delete(service: String, account: String) -> Int32 {
    #if os(macOS)
      let query = baseQuery(service: service, account: account)
      return SecItemDelete(query as CFDictionary)
    #else
      return KeychainStatus.unimplemented
    #endif
  }

  #if os(macOS)
    private func baseQuery(service: String, account: String) -> [String: Any] {
      [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: account,
      ]
    }
  #endif
}

/// Shared non-destructive Keychain generic-password operations used by `DestinationSecretStore`
/// and `KeychainStore`. Never deletes an existing secret on update ACL/lock failures.
public struct KeychainGenericPasswordStore: Sendable {
  public enum OperationError: Error, Sendable, Equatable {
    case accessDenied(Int32)
    case unhandledStatus(Int32)
    case unsupportedPlatform
  }

  public let service: String
  public let backend: any KeychainBackend

  public init(service: String, backend: any KeychainBackend = SystemKeychainBackend()) {
    self.service = service
    self.backend = backend
  }

  public func secretPresence(account: String) -> KeychainPresence {
    guard backend.isAvailable else {
      return .missing
    }
    let (status, _) = backend.copyMatching(
      service: service, account: account, returnType: .attributes)
    if status == KeychainStatus.success {
      return .present
    }
    if status == KeychainStatus.itemNotFound {
      return .missing
    }
    return .accessDenied(status)
  }

  public func hasSecret(account: String) -> Bool {
    secretPresence(account: account) == .present
  }

  public func deleteSecret(account: String) throws(OperationError) {
    guard backend.isAvailable else {
      throw .unsupportedPlatform
    }
    let status = backend.delete(service: service, account: account)
    guard status == KeychainStatus.success || status == KeychainStatus.itemNotFound else {
      throw mapStatusError(status)
    }
  }

  /// Updates an existing secret in place, adding only when `errSecItemNotFound` is returned.
  /// Never deletes existing items when update fails due to lock or ACL denial.
  public func saveSecret(_ data: Data, account: String) throws(OperationError) {
    guard backend.isAvailable else {
      throw .unsupportedPlatform
    }
    let updateStatus = backend.update(service: service, account: account, data: data)
    if updateStatus == KeychainStatus.success {
      return
    }
    if updateStatus == KeychainStatus.itemNotFound {
      let addStatus = backend.add(service: service, account: account, data: data)
      guard addStatus == KeychainStatus.success else {
        throw mapStatusError(addStatus)
      }
      return
    }
    throw mapStatusError(updateStatus)
  }

  /// Explicit caller-initiated replacement for manual recovery of stale-ACL items (`errSecAuthFailed`).
  /// Still refuses to delete if the Keychain is locked (`errSecInteractionNotAllowed`) or canceled.
  public func replaceSecret(_ data: Data, account: String) throws(OperationError) {
    do {
      try saveSecret(data, account: account)
    } catch .accessDenied(let status) where status == KeychainStatus.authFailed {
      try deleteSecret(account: account)
      let addStatus = backend.add(service: service, account: account, data: data)
      guard addStatus == KeychainStatus.success else {
        throw mapStatusError(addStatus)
      }
    }
  }

  public func loadSecret(account: String) throws(OperationError) -> Data? {
    guard backend.isAvailable else {
      throw .unsupportedPlatform
    }
    let (status, data) = backend.copyMatching(
      service: service, account: account, returnType: .data)
    if status == KeychainStatus.itemNotFound {
      return nil
    }
    guard status == KeychainStatus.success else {
      throw mapStatusError(status)
    }
    return data
  }

  private func mapStatusError(_ status: Int32) -> OperationError {
    KeychainStatus.isAccessDenied(status) ? .accessDenied(status) : .unhandledStatus(status)
  }
}

/// Generic Keychain helper scoped to `com.mac-relay.destinations` so destination secrets
/// (S3 keys, Restic passwords) stay out of `config.json`, CLI args, and logs.
public struct DestinationSecretStore: Sendable {
  private let store: KeychainGenericPasswordStore

  public var service: String { store.service }

  public init(
    service: String = RelayCorePaths.destinationsKeychainService,
    backend: any KeychainBackend = SystemKeychainBackend()
  ) {
    self.store = KeychainGenericPasswordStore(service: service, backend: backend)
  }

  public func secretPresence(account: String) -> KeychainPresence {
    store.secretPresence(account: account)
  }

  public func hasSecretResult(account: String) -> KeychainPresence {
    store.secretPresence(account: account)
  }

  public func hasSecret(account: String) -> Bool {
    store.hasSecret(account: account)
  }

  public func deleteSecret(account: String) throws {
    do {
      try store.deleteSecret(account: account)
    } catch .unsupportedPlatform {
      return
    } catch {
      throw destinationError(for: error, action: "delete")
    }
  }

  public func saveSecret(_ data: Data, account: String) throws {
    do {
      try store.saveSecret(data, account: account)
    } catch {
      throw destinationError(for: error, action: "save")
    }
  }

  public func replaceSecret(_ data: Data, account: String) throws {
    do {
      try store.replaceSecret(data, account: account)
    } catch {
      throw destinationError(for: error, action: "replace")
    }
  }

  public func loadSecret(account: String) throws -> Data? {
    do {
      return try store.loadSecret(account: account)
    } catch .unsupportedPlatform {
      return nil
    } catch {
      throw destinationError(for: error, action: "load")
    }
  }

  private func destinationError(
    for error: KeychainGenericPasswordStore.OperationError,
    action: String
  ) -> DestinationError {
    switch error {
    case .accessDenied(let status):
      return .invalidConfiguration(
        "Keychain \(action) access denied or locked (OSStatus \(status))")
    case .unhandledStatus(let status):
      return .invalidConfiguration("Keychain \(action) failed (OSStatus \(status))")
    case .unsupportedPlatform:
      return .invalidConfiguration("Keychain not supported on this platform")
    }
  }
}

public enum AWSSigV4Signer {
  public static func sign(
    request: URLRequest,
    body: Data,
    credentials: S3Credentials,
    region: String,
    service: String = "s3",
    date: Date = Date()
  ) throws -> URLRequest {
    guard let url = request.url, let host = url.host else {
      throw DestinationError.invalidConfiguration("Invalid S3 request URL")
    }
    var signed = request
    let method = (request.httpMethod ?? "GET").uppercased()
    let amzDate = formatAMZDate(date)
    let dateStamp = String(amzDate.prefix(8))
    let payloadHash = DigestUtils.sha256Hex(data: body)

    let hostHeader: String
    if let port = url.port {
      hostHeader = "\(host):\(port)"
    } else {
      hostHeader = host
    }

    signed.setValue(hostHeader, forHTTPHeaderField: "Host")
    signed.setValue(amzDate, forHTTPHeaderField: "x-amz-date")
    signed.setValue(payloadHash, forHTTPHeaderField: "x-amz-content-sha256")
    if let token = credentials.sessionToken, !token.isEmpty {
      signed.setValue(token, forHTTPHeaderField: "x-amz-security-token")
    }

    var headerMap: [String: String] = [:]
    for (k, v) in signed.allHTTPHeaderFields ?? [:] {
      headerMap[k.lowercased()] = v.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let sortedHeaderKeys = headerMap.keys.sorted()
    let canonicalHeaders =
      sortedHeaderKeys.map { "\($0):\(headerMap[$0] ?? "")\n" }.joined()
    let signedHeaders = sortedHeaderKeys.joined(separator: ";")

    let canonicalURI = url.path.isEmpty ? "/" : url.path
    let canonicalQuery = canonicalQueryString(from: url)

    let canonicalRequest = [
      method,
      canonicalURI,
      canonicalQuery,
      canonicalHeaders,
      signedHeaders,
      payloadHash,
    ].joined(separator: "\n")

    let credentialScope = "\(dateStamp)/\(region)/\(service)/aws4_request"
    let stringToSign = [
      "AWS4-HMAC-SHA256",
      amzDate,
      credentialScope,
      DigestUtils.sha256Hex(string: canonicalRequest),
    ].joined(separator: "\n")

    let signingKey = deriveSigningKey(
      secret: credentials.secretAccessKey,
      dateStamp: dateStamp,
      region: region,
      service: service
    )
    let sigData = HMAC<SHA256>.authenticationCode(
      for: Data(stringToSign.utf8), using: signingKey)
    let signature = sigData.map { String(format: "%02x", $0) }.joined()

    let authorization =
      "AWS4-HMAC-SHA256 Credential=\(credentials.accessKeyID)/\(credentialScope), SignedHeaders=\(signedHeaders), Signature=\(signature)"
    signed.setValue(authorization, forHTTPHeaderField: "Authorization")
    return signed
  }

  private static func deriveSigningKey(
    secret: String,
    dateStamp: String,
    region: String,
    service: String
  ) -> SymmetricKey {
    let kSecret = SymmetricKey(data: Data(("AWS4" + secret).utf8))
    let kDate = SymmetricKey(
      data: Data(HMAC<SHA256>.authenticationCode(for: Data(dateStamp.utf8), using: kSecret)))
    let kRegion = SymmetricKey(
      data: Data(HMAC<SHA256>.authenticationCode(for: Data(region.utf8), using: kDate)))
    let kService = SymmetricKey(
      data: Data(HMAC<SHA256>.authenticationCode(for: Data(service.utf8), using: kRegion)))
    let kSigning = SymmetricKey(
      data: Data(HMAC<SHA256>.authenticationCode(for: Data("aws4_request".utf8), using: kService)))
    return kSigning
  }

  private static func canonicalQueryString(from url: URL) -> String {
    guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
      let items = comps.queryItems, !items.isEmpty
    else {
      return ""
    }
    return
      items
      .sorted { ($0.name, $0.value ?? "") < ($1.name, $1.value ?? "") }
      .map { item in
        let n = awsEncode(item.name)
        let v = awsEncode(item.value ?? "")
        return "\(n)=\(v)"
      }
      .joined(separator: "&")
  }

  private static func awsEncode(_ raw: String) -> String {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    return raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? raw
  }

  private static func formatAMZDate(_ date: Date) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(secondsFromGMT: 0)
    f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
    return f.string(from: date)
  }
}

public final class S3CompatibleDestination: ArchiveDestination, @unchecked Sendable {
  public let id: String
  public let name: String
  public let kind: DestinationKind = .s3Compatible
  public let endpoint: String
  public let bucket: String
  public let region: String
  public let prefix: String
  public let forcePathStyle: Bool
  public let keychainAccount: String
  public let multipartThresholdBytes: Int

  private let credentialProvider: any S3CredentialProviding
  private let transport: any HTTPTransport

  public init(
    id: String,
    name: String,
    endpoint: String,
    bucket: String,
    region: String = "us-east-1",
    prefix: String = "mac-relay",
    forcePathStyle: Bool = true,
    keychainAccount: String = "",
    multipartThresholdBytes: Int = 5 * 1024 * 1024,
    credentialProvider: any S3CredentialProviding = KeychainS3CredentialProvider(),
    transport: any HTTPTransport = URLSessionHTTPTransport()
  ) {
    self.id = id
    self.name = name
    self.endpoint = endpoint.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    self.bucket = bucket
    self.region = region
    self.prefix = prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    self.forcePathStyle = forcePathStyle
    self.keychainAccount = keychainAccount.isEmpty ? id : keychainAccount
    self.multipartThresholdBytes = max(1024 * 1024, multipartThresholdBytes)
    self.credentialProvider = credentialProvider
    self.transport = transport
  }

  public func checkHealth() async throws -> DestinationHealth {
    guard !endpoint.isEmpty, !bucket.isEmpty else {
      throw DestinationError.invalidConfiguration("S3 endpoint and bucket must be non-empty.")
    }
    _ = try credentialProvider.loadCredentials(account: keychainAccount)
    let resp = try await sendSigned(method: "HEAD", objectKey: nil, queryItems: [])
    guard (200...299).contains(resp.statusCode) else {
      throw DestinationError.httpError(
        resp.statusCode, "Bucket HEAD check failed for \(bucket)")
    }
    return DestinationHealth(
      isReachable: true,
      isWritable: true,
      filesystemType: "s3",
      detail: "S3 bucket '\(bucket)' reachable at \(endpoint)"
    )
  }

  @discardableResult
  public func ensureArchiveIdentity() async throws -> ArchiveIdentity {
    _ = try await checkHealth()
    let key = objectKey(relative: ".mac-relay-archive.json")
    let resp = try await sendSigned(method: "GET", objectKey: key)
    if resp.statusCode == 200 {
      let dec = JSONDecoder()
      dec.dateDecodingStrategy = .iso8601
      if let identity = try? dec.decode(ArchiveIdentity.self, from: resp.body) {
        return identity
      }
    }
    let identity = ArchiveIdentity()
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    enc.dateEncodingStrategy = .iso8601
    let data = try enc.encode(identity)
    try await putObject(key: key, data: data)
    return identity
  }

  public func publishRevision(
    _ staged: StagedRevision,
    relativeAssetDir: String,
    intentID: String,
    journal: PublicationJournal?,
    faultInjector: FaultInjector?
  ) async throws -> PublishOutcome {
    if let faultInjector, await faultInjector.simulateSMBOffline {
      throw DestinationError.offline("Simulated offline for \(name)")
    }
    _ = try await checkHealth()

    let manifestKey = objectKey(
      relative: "\(relativeAssetDir)/\(staged.revisionName)/manifest.json")
    let existingManifestResp = try await sendSigned(method: "GET", objectKey: manifestKey)
    if existingManifestResp.statusCode == 200 {
      let ver = try await verifyRevision(
        relativeAssetDir: relativeAssetDir, revisionName: staged.revisionName)
      if ver.verified && ver.revisionFingerprint == staged.fingerprint {
        return .alreadyPresentIdentical(revisionName: staged.revisionName)
      }
      return .conflict(
        existingPath: "s3://\(bucket)/\(manifestKey)",
        reason: ver.mismatchReason ?? "S3 revision already exists with different content"
      )
    }

    if let journal {
      try? journal.updateState(intentID: intentID, state: .uploading)
    }

    // Upload media & sidecars before manifest.json & latest.json
    let orderedFiles = staged.filenames.filter { $0 != "manifest.json" } + ["manifest.json"]
    for filename in orderedFiles {
      let fileURL = staged.directoryURL.appendingPathComponent(filename)
      let data = try Data(contentsOf: fileURL)
      let key = objectKey(relative: "\(relativeAssetDir)/\(staged.revisionName)/\(filename)")
      if data.count > multipartThresholdBytes {
        try await putMultipartObject(key: key, data: data)
      } else {
        try await putObject(key: key, data: data)
      }
    }

    let pointer = LatestPointer(
      assetID: staged.assetID,
      currentRevision: staged.revisionName,
      revisionNumber: staged.revisionNumber,
      revisionFingerprint: staged.fingerprint,
      updatedAt: Date()
    )
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    enc.dateEncodingStrategy = .iso8601
    let pointerData = try enc.encode(pointer)
    try await putObject(
      key: objectKey(relative: "\(relativeAssetDir)/latest.json"), data: pointerData)

    return .published(revisionName: staged.revisionName, verifiedAt: Date())
  }

  public func readLatestPointer(relativeAssetDir: String) async throws -> LatestPointer? {
    let key = objectKey(relative: "\(relativeAssetDir)/latest.json")
    let resp = try await sendSigned(method: "GET", objectKey: key)
    if resp.statusCode == 404 { return nil }
    guard (200...299).contains(resp.statusCode) else {
      throw DestinationError.httpError(resp.statusCode, "GET latest.json failed")
    }
    let dec = JSONDecoder()
    dec.dateDecodingStrategy = .iso8601
    return try dec.decode(LatestPointer.self, from: resp.body)
  }

  public func verifyRevision(relativeAssetDir: String, revisionName: String) async throws
    -> RevisionVerificationResult
  {
    let manifestKey = objectKey(relative: "\(relativeAssetDir)/\(revisionName)/manifest.json")
    let mResp = try await sendSigned(method: "GET", objectKey: manifestKey)
    guard mResp.statusCode == 200 else {
      return RevisionVerificationResult(
        verified: false, mismatchReason: "Missing S3 manifest.json (HTTP \(mResp.statusCode))")
    }
    let dec = JSONDecoder()
    dec.dateDecodingStrategy = .iso8601
    guard let manifest = try? dec.decode(ArchiveManifest.self, from: mResp.body) else {
      return RevisionVerificationResult(verified: false, mismatchReason: "Corrupt manifest.json")
    }

    var verifiedFiles: [String] = []
    for comp in manifest.components {
      let key = objectKey(relative: "\(relativeAssetDir)/\(revisionName)/\(comp.filename)")
      let resp = try await sendSigned(method: "GET", objectKey: key)
      guard resp.statusCode == 200 else {
        return RevisionVerificationResult(
          verified: false,
          revisionFingerprint: manifest.revisionFingerprint,
          verifiedFiles: verifiedFiles,
          mismatchReason: "Missing S3 object \(comp.filename)"
        )
      }
      let actualSha = DigestUtils.sha256Hex(data: resp.body)
      guard actualSha == comp.sha256 else {
        return RevisionVerificationResult(
          verified: false,
          revisionFingerprint: manifest.revisionFingerprint,
          verifiedFiles: verifiedFiles,
          mismatchReason: "SHA-256 mismatch on S3 object \(comp.filename)"
        )
      }
      verifiedFiles.append(comp.filename)
    }

    return RevisionVerificationResult(
      verified: true,
      revisionFingerprint: manifest.revisionFingerprint,
      verifiedFiles: verifiedFiles,
      mismatchReason: nil
    )
  }

  public func listAssetDirectories() async throws -> [String] {
    let prefixQuery = prefix.isEmpty ? "" : "\(prefix)/"
    let resp = try await sendSigned(
      method: "GET",
      objectKey: nil,
      queryItems: [
        URLQueryItem(name: "list-type", value: "2"),
        URLQueryItem(name: "prefix", value: prefixQuery),
      ]
    )
    guard resp.statusCode == 200 else {
      throw DestinationError.httpError(resp.statusCode, "S3 list objects failed")
    }
    let xml = String(decoding: resp.body, as: UTF8.self)
    var dirs: Set<String> = []
    let keys = Self.extractXMLTags(named: "Key", from: xml)
    for k in keys where k.hasSuffix("/latest.json") {
      var trimmed = k
      if !prefixQuery.isEmpty && trimmed.hasPrefix(prefixQuery) {
        trimmed = String(trimmed.dropFirst(prefixQuery.count))
      }
      if trimmed.hasSuffix("/latest.json") {
        dirs.insert(String(trimmed.dropLast("/latest.json".count)))
      }
    }
    return dirs.sorted()
  }

  public func restoreRevision(relativeAssetDir: String, revisionName: String, to localDir: URL)
    async throws
  {
    let ver = try await verifyRevision(
      relativeAssetDir: relativeAssetDir, revisionName: revisionName)
    guard ver.verified else {
      throw DestinationError.verificationFailed(
        ver.mismatchReason ?? "S3 revision verification failed before restore")
    }

    let fm = FileManager.default
    try fm.createDirectory(at: localDir, withIntermediateDirectories: true)

    let filesToFetch = ver.verifiedFiles + ["manifest.json"]
    for filename in filesToFetch {
      let key = objectKey(relative: "\(relativeAssetDir)/\(revisionName)/\(filename)")
      let resp = try await sendSigned(method: "GET", objectKey: key)
      guard resp.statusCode == 200 else {
        throw DestinationError.httpError(resp.statusCode, "Restore GET failed for \(filename)")
      }
      try resp.body.write(to: localDir.appendingPathComponent(filename), options: .atomic)
    }
  }

  public func cleanupTemp(relativeAssetDir: String, intentID: String) async {
    // S3 single/multipart unfinished uploads don't pollute immutable revision keys
  }

  private func objectKey(relative: String) -> String {
    let clean = relative.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    return prefix.isEmpty ? clean : "\(prefix)/\(clean)"
  }

  private func buildURL(objectKey: String?, queryItems: [URLQueryItem]) throws -> URL {
    let base: String
    if forcePathStyle {
      base = objectKey.map { "\(endpoint)/\(bucket)/\($0)" } ?? "\(endpoint)/\(bucket)"
    } else {
      guard let url = URL(string: endpoint), let scheme = url.scheme, let host = url.host else {
        throw DestinationError.invalidConfiguration("Invalid S3 endpoint URL: \(endpoint)")
      }
      let portSuffix = url.port.map { ":\($0)" } ?? ""
      let vhBase = "\(scheme)://\(bucket).\(host)\(portSuffix)"
      base = objectKey.map { "\(vhBase)/\($0)" } ?? vhBase
    }
    guard var comps = URLComponents(string: base) else {
      throw DestinationError.invalidConfiguration("Could not construct S3 URL from \(base)")
    }
    if !queryItems.isEmpty {
      comps.queryItems = queryItems
    }
    guard let finalURL = comps.url else {
      throw DestinationError.invalidConfiguration("Invalid S3 URL components")
    }
    return finalURL
  }

  private func sendSigned(
    method: String,
    objectKey: String?,
    queryItems: [URLQueryItem] = [],
    body: Data = Data()
  ) async throws -> HTTPResponseData {
    let url = try buildURL(objectKey: objectKey, queryItems: queryItems)
    var req = URLRequest(url: url)
    req.httpMethod = method
    if !body.isEmpty {
      req.httpBody = body
    }
    let creds = try credentialProvider.loadCredentials(account: keychainAccount)
    let signed = try AWSSigV4Signer.sign(
      request: req, body: body, credentials: creds, region: region)
    return try await transport.send(signed)
  }

  private func putObject(key: String, data: Data) async throws {
    let resp = try await sendSigned(method: "PUT", objectKey: key, body: data)
    guard (200...299).contains(resp.statusCode) else {
      throw DestinationError.httpError(
        resp.statusCode, "PUT \(key) failed: \(String(decoding: resp.body, as: UTF8.self))")
    }
  }

  private func putMultipartObject(key: String, data: Data) async throws {
    let initResp = try await sendSigned(
      method: "POST",
      objectKey: key,
      queryItems: [URLQueryItem(name: "uploads", value: "")]
    )
    guard (200...299).contains(initResp.statusCode) else {
      throw DestinationError.httpError(initResp.statusCode, "Multipart initiate failed for \(key)")
    }
    let xml = String(decoding: initResp.body, as: UTF8.self)
    guard let uploadID = Self.extractXMLTags(named: "UploadId", from: xml).first, !uploadID.isEmpty
    else {
      throw DestinationError.invalidConfiguration("S3 multipart response missing UploadId")
    }

    let partSize = multipartThresholdBytes
    var offset = 0
    var partNum = 1
    var completedParts: [(Int, String)] = []
    while offset < data.count {
      let end = min(data.count, offset + partSize)
      let slice = Data(data[offset..<end])
      let partResp = try await sendSigned(
        method: "PUT",
        objectKey: key,
        queryItems: [
          URLQueryItem(name: "partNumber", value: "\(partNum)"),
          URLQueryItem(name: "uploadId", value: uploadID),
        ],
        body: slice
      )
      guard (200...299).contains(partResp.statusCode) else {
        throw DestinationError.httpError(partResp.statusCode, "Multipart part \(partNum) failed")
      }
      let etag = partResp.headers["etag"] ?? "\"\(DigestUtils.sha256Hex(data: slice).prefix(16))\""
      completedParts.append((partNum, etag))
      offset = end
      partNum += 1
    }

    let completeXML =
      "<CompleteMultipartUpload>"
      + completedParts.map { "<Part><PartNumber>\($0.0)</PartNumber><ETag>\($0.1)</ETag></Part>" }
      .joined()
      + "</CompleteMultipartUpload>"

    let completeResp = try await sendSigned(
      method: "POST",
      objectKey: key,
      queryItems: [URLQueryItem(name: "uploadId", value: uploadID)],
      body: Data(completeXML.utf8)
    )
    guard (200...299).contains(completeResp.statusCode) else {
      throw DestinationError.httpError(
        completeResp.statusCode, "Multipart complete failed for \(key)")
    }
  }

  private static func extractXMLTags(named tag: String, from xml: String) -> [String] {
    let pattern = "<\(tag)>(.*?)</\(tag)>"
    guard
      let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators])
    else {
      return []
    }
    let range = NSRange(xml.startIndex..<xml.endIndex, in: xml)
    return regex.matches(in: xml, range: range).compactMap { match in
      guard match.numberOfRanges >= 2, let r = Range(match.range(at: 1), in: xml) else {
        return nil
      }
      return String(xml[r])
    }
  }
}
