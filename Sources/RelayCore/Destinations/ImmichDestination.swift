import Foundation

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
  let preferredLibrary: PreferredLibrary
  let syncFavorites: Bool
  let syncDatesAndLocations: Bool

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

  public func listAssetDirectories() async throws -> [String] {
    indexedByRelDir.keys.sorted()
  }

  func resetActiveEndpoint() {
    activeEndpoint = nil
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

extension ImmichDestination {
  func createStack(assetIDs: [String]) async throws {
    let data = try JSONSerialization.data(withJSONObject: ["assetIds": assetIDs])
    _ = try await sendAPIRequest(
      method: "POST",
      apiPath: "/stacks",
      contentType: "application/json",
      body: data
    )
  }

  func syncAlbums(_ albumNames: [String], assetID: String) async throws {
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

  func syncTags(_ keywords: [String], assetID: String) async throws {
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

  func syncFaces(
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
}

extension ImmichDestination {
  // MARK: - Sticky Multi-URL Failover HTTP Engine

  func sendAPIRequest(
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
}
