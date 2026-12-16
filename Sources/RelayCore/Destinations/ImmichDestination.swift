import Foundation

public protocol ImmichCredentialProviding: Sendable {
  func loadAPIKey(account: String) throws -> String
}

public struct KeychainImmichCredentialProvider: ImmichCredentialProviding {
  public let service: String

  public init(service: String = RelayCorePaths.destinationsKeychainService) {
    self.service = service
  }

  public func loadAPIKey(account: String) throws -> String {
    guard let data = try DestinationSecretStore(service: service).loadSecret(account: account),
      let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(
        in: .whitespacesAndNewlines),
      !raw.isEmpty
    else {
      throw DestinationError.invalidConfiguration(
        "Missing Immich API Key in Keychain for service '\(service)', account '\(account)'."
      )
    }
    return raw
  }
}

public struct StaticImmichCredentialProvider: ImmichCredentialProviding {
  private let apiKey: String

  public init(_ apiKey: String) {
    self.apiKey = apiKey
  }

  public func loadAPIKey(account: String) throws -> String {
    apiKey
  }
}

// MARK: - Immich REST API DTOs

public struct ImmichSyncFeatureFlags: Codable, Sendable, Equatable {
  public var deviceID: String
  public var syncAlbums: Bool
  public var syncStacks: Bool
  public var syncTags: Bool
  public var syncPeopleAndFaces: Bool

  public init(
    deviceID: String = "mac-relay",
    syncAlbums: Bool = true,
    syncStacks: Bool = true,
    syncTags: Bool = true,
    syncPeopleAndFaces: Bool = true
  ) {
    self.deviceID = deviceID.isEmpty ? "mac-relay" : deviceID
    self.syncAlbums = syncAlbums
    self.syncStacks = syncStacks
    self.syncTags = syncTags
    self.syncPeopleAndFaces = syncPeopleAndFaces
  }
}

public struct ImmichIndexedAsset: Codable, Sendable, Equatable {
  public var assetID: String
  public var relativeAssetDir: String
  public var immichAssetID: String
  public var immichCompanionIDs: [String]
  public var primarySHA1Base64: String?
  public var revisionName: String
  public var revisionNumber: Int
  public var revisionFingerprint: String
  public var manifest: ArchiveManifest?
  public var updatedAt: Date

  public init(
    assetID: String,
    relativeAssetDir: String,
    immichAssetID: String,
    immichCompanionIDs: [String] = [],
    primarySHA1Base64: String? = nil,
    revisionName: String,
    revisionNumber: Int,
    revisionFingerprint: String,
    manifest: ArchiveManifest? = nil,
    updatedAt: Date = Date()
  ) {
    self.assetID = assetID
    self.relativeAssetDir = relativeAssetDir
    self.immichAssetID = immichAssetID
    self.immichCompanionIDs = immichCompanionIDs
    self.primarySHA1Base64 = primarySHA1Base64
    self.revisionName = revisionName
    self.revisionNumber = revisionNumber
    self.revisionFingerprint = revisionFingerprint
    self.manifest = manifest
    self.updatedAt = updatedAt
  }
}

public struct ImmichRemoteExif: Codable, Sendable, Equatable {
  public let description: String?
  public let latitude: Double?
  public let longitude: Double?
  public let dateTimeOriginal: String?
  public let exifImageWidth: Int?
  public let exifImageHeight: Int?
}

public struct ImmichRemoteAsset: Codable, Sendable, Equatable {
  public let id: String
  public let deviceAssetId: String?
  public let originalFileName: String?
  public let checksum: String?
  public let fileCreatedAt: String?
  public let fileModifiedAt: String?
  public let updatedAt: String?
  public let isFavorite: Bool?
  public let isTrashed: Bool?
  public let type: String?
  public let exifInfo: ImmichRemoteExif?
}

public struct ImmichRemoteAlbum: Codable, Sendable, Equatable {
  public let id: String
  public let albumName: String
  public let assetCount: Int?
  public let assets: [ImmichRemoteAsset]?
}

public struct ImmichRemoteTag: Codable, Sendable, Equatable {
  public let id: String
  public let name: String?
  public let value: String?
}

public struct ImmichRemotePerson: Codable, Sendable, Equatable {
  public let id: String
  public let name: String
}

public struct ImmichRemoteFace: Codable, Sendable, Equatable {
  public let id: String
  public let boundingBoxX1: Int
  public let boundingBoxY1: Int
  public let boundingBoxX2: Int
  public let boundingBoxY2: Int
  public let imageWidth: Int
  public let imageHeight: Int
  public let person: ImmichRemotePerson?
}

private struct ImmichBulkCheckRequest: Encodable {
  struct Item: Encodable {
    let id: String
    let checksum: String
  }
  let assets: [Item]
}

private struct ImmichBulkCheckResponse: Decodable {
  struct Item: Decodable {
    let id: String
    let action: String
    let assetId: String?
  }
  let results: [Item]
}

private struct ImmichUploadResponse: Decodable {
  let id: String
  let status: String?
}

private struct ImmichSearchMetadataResponse: Decodable {
  struct AssetsPage: Decodable {
    let items: [ImmichRemoteAsset]
  }
  let assets: AssetsPage
}

private struct ImmichPeopleListResponse: Decodable {
  let people: [ImmichRemotePerson]
}

private struct ImmichUserMeResponse: Decodable {
  let email: String?
  let name: String?
}

// MARK: - ImmichDestination Actor

public actor ImmichDestination: ArchiveDestination {
  public nonisolated let id: String
  public nonisolated let name: String
  public nonisolated let kind: DestinationKind = .immich

  public let endpoints: [NetworkShareEndpoint]
  public let features: ImmichSyncFeatureFlags
  public let keychainAccount: String
  private let credentialProvider: any ImmichCredentialProviding
  private let transport: any HTTPTransport
  private let indexFileURL: URL
  private let preferredLibrary: PreferredLibrary
  private let syncFavorites: Bool
  private let syncDatesAndLocations: Bool

  private var activeEndpoint: NetworkShareEndpoint?
  private var lastFailedEndpointID: String?
  private var indexedByRelDir: [String: ImmichIndexedAsset] = [:]
  private var cachedAlbumIDByName: [String: String] = [:]
  private var cachedTagIDByName: [String: String] = [:]
  private var cachedPersonIDByLowerName: [String: String] = [:]

  public init(
    id: String,
    name: String,
    endpoints: [NetworkShareEndpoint],
    features: ImmichSyncFeatureFlags = ImmichSyncFeatureFlags(),
    keychainAccount: String = "",
    credentialProvider: any ImmichCredentialProviding = KeychainImmichCredentialProvider(),
    transport: any HTTPTransport = URLSessionHTTPTransport(),
    indexFileURL: URL? = nil,
    preferredLibrary: PreferredLibrary = .immich,
    syncFavorites: Bool = false,
    syncDatesAndLocations: Bool = false
  ) {
    self.id = id
    self.name = name
    self.endpoints = endpoints
    self.features = features
    self.keychainAccount = keychainAccount.isEmpty ? id : keychainAccount
    self.credentialProvider = credentialProvider
    self.transport = transport
    self.preferredLibrary = preferredLibrary
    self.syncFavorites = syncFavorites
    self.syncDatesAndLocations = syncDatesAndLocations
    self.indexFileURL = indexFileURL ?? Self.defaultIndexFileURL(destinationID: id)
    self.indexedByRelDir = Self.loadIndex(from: self.indexFileURL)
  }

  public func activeEndpointSummary() -> String? {
    guard let ep = activeEndpoint else { return nil }
    return "[\(ep.label)] \(ep.shareURL)"
  }

  public func indexedAsset(forRelativeDir relDir: String) -> ImmichIndexedAsset? {
    indexedByRelDir[relDir]
  }

  public func indexedAsset(forAssetID assetID: String) -> ImmichIndexedAsset? {
    indexedByRelDir.values.first { $0.assetID == assetID }
  }

  public func indexedAsset(forImmichID immichID: String) -> ImmichIndexedAsset? {
    indexedByRelDir.values.first {
      $0.immichAssetID == immichID || $0.immichCompanionIDs.contains(immichID)
    }
  }

  public func allIndexedAssets() -> [ImmichIndexedAsset] {
    Array(indexedByRelDir.values)
  }

  public func recordExternalIndexUpdate(_ entry: ImmichIndexedAsset) throws {
    indexedByRelDir[entry.relativeAssetDir] = entry
    try saveIndex()
  }

  // MARK: - ArchiveDestination Protocol

  public func checkHealth() async throws -> DestinationHealth {
    let ping = try await sendAPIRequest(method: "GET", apiPath: "/server/ping")
    guard (200..<300).contains(ping.statusCode) else {
      throw DestinationError.httpError(ping.statusCode, "Immich ping failed")
    }
    let me = try await sendAPIRequest(method: "GET", apiPath: "/users/me")
    guard (200..<300).contains(me.statusCode) else {
      throw DestinationError.httpError(
        me.statusCode, "Immich authentication failed (check API key)")
    }
    let user = try? JSONDecoder().decode(ImmichUserMeResponse.self, from: me.body)
    let userLabel = user?.email ?? user?.name ?? "authenticated"
    let epLabel = activeEndpoint?.label ?? "Immich"
    return DestinationHealth(
      isReachable: true,
      isWritable: true,
      filesystemType: "immich-api",
      detail: "Immich [\(epLabel)] · \(userLabel)"
    )
  }

  public func ensureArchiveIdentity() async throws -> ArchiveIdentity {
    _ = try await checkHealth()
    return ArchiveIdentity(
      archiveID: id,
      createdAt: Date(),
      generator: "Mac Relay ImmichDestination"
    )
  }

  public func publishRevision(
    _ staged: StagedRevision,
    relativeAssetDir: String,
    intentID: String,
    journal: PublicationJournal?,
    faultInjector: FaultInjector?
  ) async throws -> PublishOutcome {
    if let faultInjector, await faultInjector.simulateSMBOffline {
      activeEndpoint = nil
      throw DestinationError.offline("Simulated Immich server offline (\(name))")
    }

    if let journal {
      try? journal.updateState(intentID: intentID, state: .uploading)
    }

    if let faultInjector, await faultInjector.crashBeforePublish {
      throw SimulatedFaultError.beforePublish(intentID: intentID)
    }

    if let existing = indexedByRelDir[relativeAssetDir],
      existing.revisionFingerprint == staged.fingerprint,
      let ver = try? await verifyRevision(
        relativeAssetDir: relativeAssetDir, revisionName: staged.revisionName),
      ver.verified
    {
      return .alreadyPresentIdentical(revisionName: staged.revisionName)
    }

    if let faultInjector, await faultInjector.consumeSMBMidCopyFailure() {
      activeEndpoint = nil
      throw SimulatedFaultError.disconnectedMidCopy(filename: staged.filenames.first ?? "asset")
    }

    let manifest = staged.manifest
    let mediaRoles: Set<String> = [
      "original_photo", "original_video", "paired_live_video", "alternate_raw_or_jpeg",
      "edited_full_size_photo", "edited_full_size_video", "edited_full_size_paired_video",
    ]
    let candidates: [(role: String, filename: String, url: URL)] = staged.filenames.compactMap {
      fname in
      let lower = fname.lowercased()
      if lower == "manifest.json" || lower.hasSuffix(".xmp") || lower.hasSuffix(".aae") {
        return nil
      }
      let role = manifest?.components.first(where: { $0.filename == fname })?.role ?? ""
      if role == "metadata_xmp" || role == "manifest" || role == "adjustment_data" {
        return nil
      }
      if !role.isEmpty && !mediaRoles.contains(role) && role != "other" {
        return nil
      }
      return (role, fname, staged.directoryURL.appendingPathComponent(fname))
    }

    let primaryCandidate =
      candidates.first(where: { $0.role == "original_photo" || $0.role == "original_video" })
      ?? candidates.first

    guard let primary = primaryCandidate else {
      throw DestinationError.verificationFailed(
        "No media component found in staged revision \(staged.revisionName)")
    }

    // Load optional XMP sidecar bytes
    let xmpFilename =
      manifest?.components.first(where: { $0.role == "metadata_xmp" })?.filename ?? "metadata.xmp"
    let xmpURL = staged.directoryURL.appendingPathComponent(xmpFilename)
    let xmpData =
      FileManager.default.fileExists(atPath: xmpURL.path) ? try? Data(contentsOf: xmpURL) : nil

    // Compute SHA-1 for all candidate binaries and bulk check deduplication
    var sha1ByFilename: [String: String] = [:]
    var bulkItems: [ImmichBulkCheckRequest.Item] = []
    for item in candidates {
      let sha1B64 = try DigestUtils.sha1Base64(fileURL: item.url)
      sha1ByFilename[item.filename] = sha1B64
      bulkItems.append(ImmichBulkCheckRequest.Item(id: item.filename, checksum: sha1B64))
    }
    let bulkMap = try await bulkUploadCheck(items: bulkItems)

    // Upload Live Photo paired video first so primary image links `livePhotoVideoId`
    var liveVideoAssetID: String?
    if let liveComp = candidates.first(where: { $0.role == "paired_live_video" }) {
      liveVideoAssetID = try await uploadOrReuseCandidate(
        liveComp,
        bulkResult: bulkMap[liveComp.filename],
        deviceAssetSuffix: "live",
        manifest: manifest,
        livePhotoVideoID: nil,
        sidecarXMP: nil
      )
    }

    // Upload or reuse primary media
    let primaryAssetID = try await uploadOrReuseCandidate(
      primary,
      bulkResult: bulkMap[primary.filename],
      deviceAssetSuffix: "primary",
      manifest: manifest,
      livePhotoVideoID: liveVideoAssetID,
      sidecarXMP: xmpData
    )

    // Upload alternate RAW/JPEG or edited renders as companions
    var companionIDs: [String] = []
    if let liveVideoAssetID {
      companionIDs.append(liveVideoAssetID)
    }
    var stackCandidates: [String] = [primaryAssetID]
    for item in candidates
    where item.filename != primary.filename && item.role != "paired_live_video" {
      let compID = try await uploadOrReuseCandidate(
        item,
        bulkResult: bulkMap[item.filename],
        deviceAssetSuffix: item.role.isEmpty ? item.filename : item.role,
        manifest: manifest,
        livePhotoVideoID: nil,
        sidecarXMP: nil
      )
      companionIDs.append(compID)
      if item.role == "alternate_raw_or_jpeg" || item.role == "edited_full_size_photo"
        || item.role == "edited_full_size_video"
      {
        stackCandidates.append(compID)
      }
    }

    // Sync metadata updates (caption, backdated date, GPS, favorite) in-place on primary asset
    var accepted = manifest
    if let manifest {
      var edits: LibraryEdits?
      if syncFavorites || syncDatesAndLocations,
        let previous = indexedByRelDir[relativeAssetDir],
        previous.immichAssetID == primaryAssetID
      {
        let response = try await sendAPIRequest(method: "GET", apiPath: "/assets/\(primaryAssetID)")
        guard (200..<300).contains(response.statusCode),
          let remote = try? JSONDecoder().decode(ImmichRemoteAsset.self, from: response.body),
          remote.id == primaryAssetID, remote.isTrashed != true
        else {
          throw DestinationError.invalidConfiguration(
            "Check the existing Immich asset before syncing edits.")
        }
        edits = LibraryEdits(
          baseline: previous.manifest, localFavorite: manifest.isFavorite,
          localDate: manifest.effectiveCreationDate, latitude: manifest.latitude,
          longitude: manifest.longitude, remote: remote, preferred: preferredLibrary)
        // Keep the original baseline until a manual import accepts a winning remote edit.
        if let baseline = previous.manifest {
          if syncFavorites && edits?.favorite == .immich {
            accepted?.isFavorite = baseline.isFavorite
          }
          if syncDatesAndLocations && edits?.date == .immich {
            accepted?.effectiveCreationDate = baseline.effectiveCreationDate
          }
          if syncDatesAndLocations && edits?.location == .immich {
            accepted?.latitude = baseline.latitude
            accepted?.longitude = baseline.longitude
          }
        }
      }
      try await updateAssetMetadata(assetID: primaryAssetID, manifest: manifest, edits: edits)

      if features.syncStacks && stackCandidates.count > 1 {
        let uniqueStack = Array(NSOrderedSet(array: stackCandidates).compactMap { $0 as? String })
        if uniqueStack.count > 1 {
          try? await createStack(assetIDs: uniqueStack)
        }
      }

      if features.syncAlbums && !manifest.albumNames.isEmpty {
        try await syncAlbums(manifest.albumNames, assetID: primaryAssetID)
      }

      if features.syncTags && !manifest.keywords.isEmpty {
        try await syncTags(manifest.keywords, assetID: primaryAssetID)
      }

      if features.syncPeopleAndFaces && !manifest.faceRegions.isEmpty {
        try await syncFaces(
          manifest.faceRegions,
          assetID: primaryAssetID,
          fallbackWidth: manifest.pixelWidth,
          fallbackHeight: manifest.pixelHeight
        )
      }
    }

    if let faultInjector, await faultInjector.crashAfterPublishBeforeCommit {
      throw SimulatedFaultError.afterPublishBeforeCommit(intentID: intentID)
    }

    let entry = ImmichIndexedAsset(
      assetID: staged.assetID,
      relativeAssetDir: relativeAssetDir,
      immichAssetID: primaryAssetID,
      immichCompanionIDs: companionIDs,
      primarySHA1Base64: sha1ByFilename[primary.filename],
      revisionName: staged.revisionName,
      revisionNumber: staged.revisionNumber,
      revisionFingerprint: staged.fingerprint,
      manifest: accepted,
      updatedAt: Date()
    )
    indexedByRelDir[relativeAssetDir] = entry
    try saveIndex()

    return .published(revisionName: staged.revisionName, verifiedAt: Date())
  }

  public func readLatestPointer(relativeAssetDir: String) async throws -> LatestPointer? {
    guard let entry = indexedByRelDir[relativeAssetDir] else { return nil }
    return LatestPointer(
      assetID: entry.assetID,
      currentRevision: entry.revisionName,
      revisionNumber: entry.revisionNumber,
      revisionFingerprint: entry.revisionFingerprint,
      updatedAt: entry.updatedAt
    )
  }

  public func verifyRevision(relativeAssetDir: String, revisionName: String) async throws
    -> RevisionVerificationResult
  {
    guard let entry = indexedByRelDir[relativeAssetDir] else {
      return RevisionVerificationResult(
        verified: false, mismatchReason: "Not found in Immich index")
    }
    guard entry.revisionName == revisionName else {
      return RevisionVerificationResult(
        verified: false,
        mismatchReason: "Revision mismatch: expected \(revisionName), indexed \(entry.revisionName)"
      )
    }
    let resp = try await sendAPIRequest(method: "GET", apiPath: "/assets/\(entry.immichAssetID)")
    if resp.statusCode == 404 {
      return RevisionVerificationResult(
        verified: false,
        mismatchReason: "Immich asset \(entry.immichAssetID) missing on server")
    }
    guard (200..<300).contains(resp.statusCode) else {
      return RevisionVerificationResult(
        verified: false,
        mismatchReason: "Immich HTTP \(resp.statusCode)")
    }
    if let remote = try? JSONDecoder().decode(ImmichRemoteAsset.self, from: resp.body),
      remote.isTrashed == true
    {
      return RevisionVerificationResult(
        verified: false, mismatchReason: "Immich asset \(entry.immichAssetID) is trashed")
    }
    return RevisionVerificationResult(
      verified: true,
      revisionFingerprint: entry.revisionFingerprint,
      verifiedFiles: entry.manifest?.components.map(\.filename) ?? []
    )
  }

  public func listAssetDirectories() async throws -> [String] {
    indexedByRelDir.keys.sorted()
  }

  public func restoreRevision(relativeAssetDir: String, revisionName: String, to localDir: URL)
    async throws
  {
    guard let entry = indexedByRelDir[relativeAssetDir], entry.revisionName == revisionName else {
      throw DestinationError.verificationFailed(
        "No indexed Immich revision \(revisionName) for \(relativeAssetDir)")
    }
    try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)

    let origComp =
      entry.manifest?.components.first(where: {
        $0.role == "original_photo" || $0.role == "original_video"
      }) ?? entry.manifest?.components.first
    let targetName = origComp?.filename ?? "restored_asset.bin"
    try await downloadOriginal(
      assetID: entry.immichAssetID,
      to: localDir.appendingPathComponent(targetName)
    )
    if let manifest = entry.manifest {
      let enc = JSONEncoder()
      enc.dateEncodingStrategy = .iso8601
      enc.outputFormatting = [.prettyPrinted, .sortedKeys]
      let data = try enc.encode(manifest)
      try data.write(to: localDir.appendingPathComponent("manifest.json"), options: .atomic)
    }
  }

  public func cleanupTemp(relativeAssetDir: String, intentID: String) async {
    // Stateless HTTP uploads do not leave remote `.tmp` folders.
  }

  // MARK: - Remote Query Helpers (for Two-Way Sync & Verification)

  public func listRemoteAssets(page: Int = 1, size: Int = 100) async throws -> [ImmichRemoteAsset] {
    let body = try JSONSerialization.data(withJSONObject: [
      "page": page,
      "size": size,
      "withExif": true,
      "isTrashed": false,
    ])
    let resp = try await sendAPIRequest(
      method: "POST",
      apiPath: "/search/metadata",
      contentType: "application/json",
      body: body
    )
    guard (200..<300).contains(resp.statusCode) else {
      throw DestinationError.httpError(resp.statusCode, "Immich /search/metadata failed")
    }
    let decoded = try JSONDecoder().decode(ImmichSearchMetadataResponse.self, from: resp.body)
    return decoded.assets.items
  }

  public func listRemoteAlbums() async throws -> [ImmichRemoteAlbum] {
    let resp = try await sendAPIRequest(method: "GET", apiPath: "/albums")
    guard (200..<300).contains(resp.statusCode) else {
      throw DestinationError.httpError(resp.statusCode, "Immich /albums failed")
    }
    return try JSONDecoder().decode([ImmichRemoteAlbum].self, from: resp.body)
  }

  public func getRemoteAlbum(id albumID: String) async throws -> ImmichRemoteAlbum {
    let resp = try await sendAPIRequest(method: "GET", apiPath: "/albums/\(albumID)")
    guard (200..<300).contains(resp.statusCode) else {
      throw DestinationError.httpError(resp.statusCode, "Immich GET /albums/\(albumID) failed")
    }
    return try JSONDecoder().decode(ImmichRemoteAlbum.self, from: resp.body)
  }

  public func downloadOriginal(assetID: String, to fileURL: URL) async throws {
    let resp = try await sendAPIRequest(
      method: "GET", apiPath: "/assets/\(assetID)/original", timeoutSeconds: 180)
    guard (200..<300).contains(resp.statusCode) else {
      throw DestinationError.httpError(
        resp.statusCode, "Immich download /assets/\(assetID)/original failed")
    }
    try FileManager.default.createDirectory(
      at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try resp.body.write(to: fileURL, options: .atomic)
  }

  // MARK: - Immich Asset Operations

  private func bulkUploadCheck(items: [ImmichBulkCheckRequest.Item]) async throws -> [String:
    ImmichBulkCheckResponse.Item]
  {
    guard !items.isEmpty else { return [:] }
    let payload = try JSONEncoder().encode(ImmichBulkCheckRequest(assets: items))
    let resp = try await sendAPIRequest(
      method: "POST",
      apiPath: "/assets/bulk-upload-check",
      contentType: "application/json",
      body: payload
    )
    guard (200..<300).contains(resp.statusCode) else {
      throw DestinationError.httpError(resp.statusCode, "Immich bulk-upload-check failed")
    }
    let decoded = try JSONDecoder().decode(ImmichBulkCheckResponse.self, from: resp.body)
    return Dictionary(uniqueKeysWithValues: decoded.results.map { ($0.id, $0) })
  }

  private func uploadOrReuseCandidate(
    _ item: (role: String, filename: String, url: URL),
    bulkResult: ImmichBulkCheckResponse.Item?,
    deviceAssetSuffix: String,
    manifest: ArchiveManifest?,
    livePhotoVideoID: String?,
    sidecarXMP: Data?
  ) async throws -> String {
    if let bulkResult, bulkResult.action == "reject", let existingID = bulkResult.assetId,
      !existingID.isEmpty
    {
      return existingID
    }

    let boundary = "----MacRelayImmich\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
    var body = Data()

    let deviceAssetID = "\(manifest?.assetID ?? item.filename)::\(deviceAssetSuffix)"
    let createdISO = Self.isoString(manifest?.effectiveCreationDate ?? Date())
    let modifiedISO = Self.isoString(manifest?.createdAt ?? Date())
    let isFav = (manifest?.isFavorite ?? false) ? "true" : "false"

    appendFormField(&body, boundary: boundary, name: "deviceAssetId", value: deviceAssetID)
    appendFormField(&body, boundary: boundary, name: "deviceId", value: features.deviceID)
    appendFormField(&body, boundary: boundary, name: "fileCreatedAt", value: createdISO)
    appendFormField(&body, boundary: boundary, name: "fileModifiedAt", value: modifiedISO)
    appendFormField(&body, boundary: boundary, name: "isFavorite", value: isFav)
    if let livePhotoVideoID, !livePhotoVideoID.isEmpty {
      appendFormField(&body, boundary: boundary, name: "livePhotoVideoId", value: livePhotoVideoID)
    }

    let originalName =
      manifest?.components
      .first(where: { $0.filename == item.filename })?
      .originalFilename
      .flatMap {
        let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
      } ?? item.filename

    let mediaBytes = try Data(contentsOf: item.url)
    let uploadFilename = Self.uploadName(originalName, data: mediaBytes)
    appendFormFile(
      &body,
      boundary: boundary,
      name: "assetData",
      filename: uploadFilename,
      contentType: Self.mimeType(forFilename: uploadFilename),
      data: mediaBytes
    )

    if let sidecarXMP {
      appendFormFile(
        &body,
        boundary: boundary,
        name: "sidecarData",
        filename: "\(uploadFilename).xmp",
        contentType: "application/rdf+xml",
        data: sidecarXMP
      )
    }

    body.append(Data("--\(boundary)--\r\n".utf8))

    let resp = try await sendAPIRequest(
      method: "POST",
      apiPath: "/assets",
      contentType: "multipart/form-data; boundary=\(boundary)",
      body: body,
      timeoutSeconds: 300
    )
    guard (200..<300).contains(resp.statusCode) else {
      let msg = String(data: resp.body, encoding: .utf8) ?? ""
      throw DestinationError.httpError(resp.statusCode, "Immich upload failed: \(msg)")
    }
    let uploaded = try JSONDecoder().decode(ImmichUploadResponse.self, from: resp.body)
    return uploaded.id
  }

  private func updateAssetMetadata(assetID: String, manifest: ArchiveManifest, edits: LibraryEdits?)
    async throws
  {
    var payload: [String: Any] = [:]
    if !syncFavorites || edits?.favorite != .immich {
      payload["isFavorite"] = manifest.isFavorite
    }
    if !syncDatesAndLocations || edits?.date != .immich {
      payload["dateTimeOriginal"] = Self.isoString(manifest.effectiveCreationDate)
    }
    let combinedDesc = [manifest.title, manifest.caption]
      .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
      .joined(separator: "\n\n")
    if !combinedDesc.isEmpty {
      payload["description"] = combinedDesc
    }
    if !syncDatesAndLocations || edits?.location != .immich,
      let lat = manifest.latitude, let lon = manifest.longitude
    {
      payload["latitude"] = lat
      payload["longitude"] = lon
    }
    guard !payload.isEmpty else { return }
    let data = try JSONSerialization.data(withJSONObject: payload)
    let resp = try await sendAPIRequest(
      method: "PUT",
      apiPath: "/assets/\(assetID)",
      contentType: "application/json",
      body: data
    )
    guard (200..<300).contains(resp.statusCode) else {
      throw DestinationError.httpError(resp.statusCode, "Immich PUT /assets/\(assetID) failed")
    }
  }

  private func createStack(assetIDs: [String]) async throws {
    let data = try JSONSerialization.data(withJSONObject: ["assetIds": assetIDs])
    _ = try await sendAPIRequest(
      method: "POST",
      apiPath: "/stacks",
      contentType: "application/json",
      body: data
    )
  }

  private func syncAlbums(_ albumNames: [String], assetID: String) async throws {
    if cachedAlbumIDByName.isEmpty {
      if let albums = try? await listRemoteAlbums() {
        for album in albums {
          cachedAlbumIDByName[album.albumName] = album.id
        }
      }
    }

    for albumName in albumNames {
      let trimmed = albumName.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { continue }
      let albumID: String
      if let existing = cachedAlbumIDByName[trimmed] {
        albumID = existing
      } else {
        let createData = try JSONSerialization.data(withJSONObject: [
          "albumName": trimmed,
          "assetIds": [assetID],
        ])
        let resp = try await sendAPIRequest(
          method: "POST",
          apiPath: "/albums",
          contentType: "application/json",
          body: createData
        )
        guard (200..<300).contains(resp.statusCode) else { continue }
        let created = try JSONDecoder().decode(ImmichRemoteAlbum.self, from: resp.body)
        cachedAlbumIDByName[trimmed] = created.id
        continue
      }

      let addData = try JSONSerialization.data(withJSONObject: ["ids": [assetID]])
      _ = try await sendAPIRequest(
        method: "PUT",
        apiPath: "/albums/\(albumID)/assets",
        contentType: "application/json",
        body: addData
      )
    }
  }

  private func syncTags(_ keywords: [String], assetID: String) async throws {
    if cachedTagIDByName.isEmpty {
      let resp = try await sendAPIRequest(method: "GET", apiPath: "/tags")
      if (200..<300).contains(resp.statusCode),
        let tags = try? JSONDecoder().decode([ImmichRemoteTag].self, from: resp.body)
      {
        for t in tags {
          if let label = t.name ?? t.value {
            cachedTagIDByName[label.lowercased()] = t.id
          }
        }
      }
    }

    for kw in keywords {
      let trimmed = kw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { continue }
      let key = trimmed.lowercased()
      let tagID: String
      if let existing = cachedTagIDByName[key] {
        tagID = existing
      } else {
        let body = try JSONSerialization.data(withJSONObject: ["name": trimmed])
        let resp = try await sendAPIRequest(
          method: "POST",
          apiPath: "/tags",
          contentType: "application/json",
          body: body
        )
        guard (200..<300).contains(resp.statusCode),
          let created = try? JSONDecoder().decode(ImmichRemoteTag.self, from: resp.body)
        else { continue }
        cachedTagIDByName[key] = created.id
        tagID = created.id
      }

      let attach = try JSONSerialization.data(withJSONObject: ["ids": [assetID]])
      _ = try await sendAPIRequest(
        method: "PUT",
        apiPath: "/tags/\(tagID)/assets",
        contentType: "application/json",
        body: attach
      )
    }
  }

  private func syncFaces(
    _ faceRegions: [FaceRegion],
    assetID: String,
    fallbackWidth: Int?,
    fallbackHeight: Int?
  ) async throws {
    if cachedPersonIDByLowerName.isEmpty {
      let resp = try await sendAPIRequest(method: "GET", apiPath: "/people")
      if (200..<300).contains(resp.statusCode),
        let decoded = try? JSONDecoder().decode(ImmichPeopleListResponse.self, from: resp.body)
      {
        for p in decoded.people where !p.name.isEmpty {
          cachedPersonIDByLowerName[p.name.lowercased()] = p.id
        }
      }
    }

    let facesResp = try await sendAPIRequest(
      method: "GET",
      apiPath:
        "/faces?id=\(assetID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? assetID)"
    )
    let remoteFaces =
      ((200..<300).contains(facesResp.statusCode)
        ? try? JSONDecoder().decode([ImmichRemoteFace].self, from: facesResp.body)
        : nil) ?? []

    let imgW = remoteFaces.first?.imageWidth ?? fallbackWidth ?? 1000
    let imgH = remoteFaces.first?.imageHeight ?? fallbackHeight ?? 1000
    guard imgW > 0, imgH > 0 else { return }

    for region in faceRegions {
      let cleanName = region.personName.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !cleanName.isEmpty else { continue }
      guard let personID = try await ensurePerson(named: cleanName) else { continue }

      let targetRect = Self.pixelRect(from: region, imageWidth: imgW, imageHeight: imgH)

      var bestFace: ImmichRemoteFace?
      var bestIoU = 0.0
      for rf in remoteFaces {
        let iou = Self.intersectionOverUnion(
          targetRect,
          x1: Double(rf.boundingBoxX1),
          y1: Double(rf.boundingBoxY1),
          x2: Double(rf.boundingBoxX2),
          y2: Double(rf.boundingBoxY2)
        )
        if iou > bestIoU {
          bestIoU = iou
          bestFace = rf
        }
      }

      if let matched = bestFace, bestIoU >= 0.30 {
        let reassignBody = try JSONSerialization.data(withJSONObject: ["id": personID])
        _ = try await sendAPIRequest(
          method: "PUT",
          apiPath: "/faces/\(matched.id)",
          contentType: "application/json",
          body: reassignBody
        )
      } else {
        let createBody = try JSONSerialization.data(withJSONObject: [
          "assetId": assetID,
          "personId": personID,
          "x": max(0, Int(targetRect.x1.rounded())),
          "y": max(0, Int(targetRect.y1.rounded())),
          "width": max(1, Int((targetRect.x2 - targetRect.x1).rounded())),
          "height": max(1, Int((targetRect.y2 - targetRect.y1).rounded())),
          "imageWidth": imgW,
          "imageHeight": imgH,
        ])
        _ = try await sendAPIRequest(
          method: "POST",
          apiPath: "/faces",
          contentType: "application/json",
          body: createBody
        )
      }
    }
  }

  private func ensurePerson(named name: String) async throws -> String? {
    let key = name.lowercased()
    if let cached = cachedPersonIDByLowerName[key] {
      return cached
    }
    let body = try JSONSerialization.data(withJSONObject: ["name": name])
    let resp = try await sendAPIRequest(
      method: "POST",
      apiPath: "/people",
      contentType: "application/json",
      body: body
    )
    guard (200..<300).contains(resp.statusCode),
      let created = try? JSONDecoder().decode(ImmichRemotePerson.self, from: resp.body)
    else { return nil }
    cachedPersonIDByLowerName[key] = created.id
    return created.id
  }

  // MARK: - Sticky Multi-URL Failover HTTP Engine

  private func sendAPIRequest(
    method: String,
    apiPath: String,
    contentType: String? = nil,
    body: Data? = nil,
    timeoutSeconds: TimeInterval = 30
  ) async throws -> HTTPResponseData {
    guard !endpoints.isEmpty else {
      throw DestinationError.invalidConfiguration(
        "No Immich server endpoints configured for destination '\(name)'.")
    }
    let apiKey = try credentialProvider.loadAPIKey(account: keychainAccount)

    // 1. Sticky active endpoint first (never flaps when healthy)
    if let current = activeEndpoint {
      do {
        let resp = try await performSingleRequest(
          endpoint: current, method: method, apiPath: apiPath, contentType: contentType,
          body: body, apiKey: apiKey, timeoutSeconds: timeoutSeconds)
        if resp.statusCode == 401 || resp.statusCode == 403 {
          let detail = Self.extractServerErrorMessage(from: resp.body)
          let msg =
            detail.map { "Immich rejected API key (\($0))" }
            ?? "Immich rejected API key — verify key & API permissions"
          throw DestinationError.httpError(resp.statusCode, msg)
        }
        if ![502, 503, 504].contains(resp.statusCode) {
          lastFailedEndpointID = nil
          return resp
        }
        lastFailedEndpointID = current.id
        activeEndpoint = nil
      } catch let err as DestinationError {
        if case .httpError(let code, _) = err, code == 401 || code == 403 {
          throw err
        }
        lastFailedEndpointID = current.id
        activeEndpoint = nil
      } catch {
        lastFailedEndpointID = current.id
        activeEndpoint = nil
      }
    }

    // 2. Try remaining endpoints in configured order
    let orderedCandidates: [NetworkShareEndpoint]
    if let failed = lastFailedEndpointID, endpoints.count > 1 {
      orderedCandidates =
        endpoints.filter { $0.id != failed } + endpoints.filter { $0.id == failed }
    } else {
      orderedCandidates = endpoints
    }

    var attemptErrors: [String] = []
    for candidate in orderedCandidates {
      do {
        let resp = try await performSingleRequest(
          endpoint: candidate, method: method, apiPath: apiPath, contentType: contentType,
          body: body, apiKey: apiKey, timeoutSeconds: timeoutSeconds)
        if resp.statusCode == 401 || resp.statusCode == 403 {
          let detail = Self.extractServerErrorMessage(from: resp.body)
          let msg =
            detail.map { "Immich rejected API key (\($0))" }
            ?? "Immich rejected API key — verify key & API permissions"
          throw DestinationError.httpError(resp.statusCode, msg)
        }
        if [502, 503, 504].contains(resp.statusCode) {
          attemptErrors.append("[\(candidate.label)] HTTP \(resp.statusCode)")
          continue
        }
        activeEndpoint = candidate
        lastFailedEndpointID = nil
        return resp
      } catch let err as DestinationError {
        if case .httpError(let code, _) = err, code == 401 || code == 403 {
          throw err
        }
        attemptErrors.append("[\(candidate.label)] \(err.localizedDescription)")
      } catch {
        attemptErrors.append("[\(candidate.label)] \(error.localizedDescription)")
      }
    }

    throw DestinationError.offline(
      "All Immich endpoints unreachable for '\(name)': " + attemptErrors.joined(separator: "; "))
  }

  private func performSingleRequest(
    endpoint: NetworkShareEndpoint,
    method: String,
    apiPath: String,
    contentType: String?,
    body: Data?,
    apiKey: String,
    timeoutSeconds: TimeInterval
  ) async throws -> HTTPResponseData {
    guard let requestURL = Self.buildEndpointURL(base: endpoint.shareURL, apiPath: apiPath) else {
      throw DestinationError.invalidConfiguration("Invalid Immich URL: \(endpoint.shareURL)")
    }
    var req = URLRequest(url: requestURL)
    req.httpMethod = method
    req.timeoutInterval = timeoutSeconds
    req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
    req.setValue("application/json", forHTTPHeaderField: "Accept")
    if let contentType {
      req.setValue(contentType, forHTTPHeaderField: "Content-Type")
    }
    req.httpBody = body
    return try await transport.send(req)
  }

  // MARK: - Helpers & Persistence

  public static func extractServerErrorMessage(from body: Data) -> String? {
    guard !body.isEmpty,
      let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
    else {
      return nil
    }
    if let s = obj["message"] as? String {
      let clean = s.trimmingCharacters(in: .whitespacesAndNewlines)
      return clean.isEmpty ? nil : clean
    }
    if let arr = obj["message"] as? [String], !arr.isEmpty {
      let joined = arr.joined(separator: "; ").trimmingCharacters(in: .whitespacesAndNewlines)
      return joined.isEmpty ? nil : joined
    }
    if let err = obj["error"] as? String {
      let clean = err.trimmingCharacters(in: .whitespacesAndNewlines)
      return clean.isEmpty ? nil : clean
    }
    return nil
  }

  public static func normalizeServerURL(_ raw: String) -> String {
    var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    while trimmed.hasSuffix("/") {
      trimmed.removeLast()
    }
    guard !trimmed.isEmpty else { return "" }
    let lower = trimmed.lowercased()
    if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
      return trimmed
    }

    let firstSlash = trimmed.firstIndex(of: "/")
    let hostPort = firstSlash.map { String(trimmed[..<$0]) } ?? trimmed
    let pathSuffix = firstSlash.map { String(trimmed[$0...]) } ?? ""

    if let colonIdx = hostPort.lastIndex(of: ":") {
      let portStr = String(hostPort[hostPort.index(after: colonIdx)...])
      if portStr == "443" || portStr == "8443" || portStr == "9443" {
        return "https://\(hostPort)\(pathSuffix)"
      }
      return "http://\(hostPort)\(pathSuffix)"
    }

    let hostLower = hostPort.lowercased()
    let isIPv4: Bool = {
      let octets = hostLower.split(separator: ".", omittingEmptySubsequences: false)
      guard octets.count == 4 else { return false }
      return octets.allSatisfy { part in
        guard let v = Int(part), v >= 0, v <= 255, String(v) == part else { return false }
        return true
      }
    }()

    if isIPv4 || hostLower == "localhost" || hostLower.hasSuffix(".local")
      || !hostLower.contains(".")
    {
      return "http://\(hostPort):2283\(pathSuffix)"
    }
    return "https://\(hostPort)\(pathSuffix)"
  }

  public static func buildEndpointURL(base: String, apiPath: String) -> URL? {
    var normalized = normalizeServerURL(base)
    while normalized.hasSuffix("/") {
      normalized.removeLast()
    }
    guard !normalized.isEmpty, URL(string: normalized)?.host != nil else { return nil }
    let apiRoot = normalized.hasSuffix("/api") ? normalized : "\(normalized)/api"
    let cleanPath = apiPath.hasPrefix("/") ? apiPath : "/\(apiPath)"
    return URL(string: apiRoot + cleanPath)
  }

  public static func pixelRect(from region: FaceRegion, imageWidth: Int, imageHeight: Int) -> (
    x1: Double, y1: Double, x2: Double, y2: Double
  ) {
    let w = Double(imageWidth)
    let h = Double(imageHeight)
    let bw = region.width * w
    let bh = region.height * h
    let x1 = max(0, min(w, region.centerX * w - bw / 2.0))
    let y1 = max(0, min(h, region.centerY * h - bh / 2.0))
    let x2 = max(x1, min(w, x1 + bw))
    let y2 = max(y1, min(h, y1 + bh))
    return (x1, y1, x2, y2)
  }

  public static func intersectionOverUnion(
    _ a: (x1: Double, y1: Double, x2: Double, y2: Double),
    x1 bx1: Double,
    y1 by1: Double,
    x2 bx2: Double,
    y2 by2: Double
  ) -> Double {
    let ix1 = max(a.x1, bx1)
    let iy1 = max(a.y1, by1)
    let ix2 = min(a.x2, bx2)
    let iy2 = min(a.y2, by2)
    let iw = max(0, ix2 - ix1)
    let ih = max(0, iy2 - iy1)
    let inter = iw * ih
    guard inter > 0 else { return 0 }
    let areaA = max(0, a.x2 - a.x1) * max(0, a.y2 - a.y1)
    let areaB = max(0, bx2 - bx1) * max(0, by2 - by1)
    let union = areaA + areaB - inter
    guard union > 0 else { return 0 }
    return inter / union
  }

  private func appendFormField(_ data: inout Data, boundary: String, name: String, value: String) {
    data.append(Data("--\(boundary)\r\n".utf8))
    data.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
    data.append(Data("\(value)\r\n".utf8))
  }

  private func appendFormFile(
    _ data: inout Data,
    boundary: String,
    name: String,
    filename: String,
    contentType: String,
    data fileData: Data
  ) {
    data.append(Data("--\(boundary)\r\n".utf8))
    data.append(
      Data(
        "Content-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\n".utf8))
    data.append(Data("Content-Type: \(contentType)\r\n\r\n".utf8))
    data.append(fileData)
    data.append(Data("\r\n".utf8))
  }

  // Photos can export an HEVC image sequence with Apple's .heics extension.
  // Use the HEIC family name accepted by Immich only on the wire. Keep every
  // frame and the original checksum, archive filename and restore manifest.
  static func uploadName(_ name: String, data: Data) -> String {
    let file = name as NSString
    guard file.pathExtension.lowercased() == "heics", data.count >= 16 else { return name }
    let boxSize = data.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
    guard boxSize >= 16, boxSize <= data.count, boxSize.isMultiple(of: 4),
      data.dropFirst(4).prefix(4).elementsEqual("ftyp".utf8)
    else { return name }
    // The first brand is followed by a minor version, then compatible brands.
    let hevc = ["heic", "heix", "hevc", "hevx", "heim", "heis", "hevm", "hevs"]
    for offset in stride(from: 8, to: boxSize, by: 4) where offset != 12 {
      let brand = String(decoding: data.dropFirst(offset).prefix(4), as: UTF8.self)
      if hevc.contains(brand) { return file.deletingPathExtension + ".heic" }
    }
    return name
  }

  private static func mimeType(forFilename filename: String) -> String {
    switch URL(fileURLWithPath: filename).pathExtension.lowercased() {
    case "heic", "heif": return "image/heic"
    case "jpg", "jpeg": return "image/jpeg"
    case "png": return "image/png"
    case "dng": return "image/x-adobe-dng"
    case "mov": return "video/quicktime"
    case "mp4", "m4v": return "video/mp4"
    default: return "application/octet-stream"
    }
  }

  private static func isoString(_ date: Date) -> String {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f.string(from: date)
  }

  private static func defaultIndexFileURL(destinationID: String) -> URL {
    let clean = destinationID.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    let suffix = clean.isEmpty ? "immich" : clean
    return RelayCorePaths.appSupportDirectory.appendingPathComponent("immich-index-\(suffix).json")
  }

  private static func loadIndex(from url: URL) -> [String: ImmichIndexedAsset] {
    guard let data = try? Data(contentsOf: url) else { return [:] }
    let dec = JSONDecoder()
    dec.dateDecodingStrategy = .iso8601
    return (try? dec.decode([String: ImmichIndexedAsset].self, from: data)) ?? [:]
  }

  private func saveIndex() throws {
    try FileManager.default.createDirectory(
      at: indexFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let enc = JSONEncoder()
    enc.dateEncodingStrategy = .iso8601
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try enc.encode(indexedByRelDir)
    try data.write(to: indexFileURL, options: .atomic)
  }
}
