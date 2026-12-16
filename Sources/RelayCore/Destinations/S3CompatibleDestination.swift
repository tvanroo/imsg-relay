import Foundation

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
}

extension S3CompatibleDestination {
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
