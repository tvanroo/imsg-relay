import Foundation
import RelayCore

/// Read-only MCP source backed by the user's already-configured Immich Destination
/// (`MultiRelayConfig` + `KeychainImmichCredentialProvider`). Uses Immich's built-in
/// CLIP Smart Search (`POST /api/search/smart`), metadata listing (`POST /api/search/metadata`),
/// asset detail (`GET /api/assets/{id}`), and fast LAN preview thumbnails.
public final class LiveImmichSourceAdapter: ImmichSourceReading, @unchecked Sendable {
  private let configStore: MultiRelayConfigStore
  private let credentialProvider: any ImmichCredentialProviding
  private let lock = NSLock()
  private var cachedWorkingBaseURL: String?

  public init(
    configStore: MultiRelayConfigStore = MultiRelayConfigStore(),
    credentialProvider: any ImmichCredentialProviding = KeychainImmichCredentialProvider()
  ) {
    self.configStore = configStore
    self.credentialProvider = credentialProvider
  }

  public func isConfigured() async -> Bool {
    resolvedDestination() != nil
  }

  public func listImmich(limit: Int = 50) async throws -> [NormalizedSourceRecord] {
    let conn = try resolveConnection()
    let clamped = max(1, min(limit, 100))
    let payload: [String: Any] = [
      "size": clamped,
      "order": "desc",
      "withExif": true,
      "withPeople": true,
      "visibility": "timeline",
    ]
    return try await search(path: "/api/search/metadata", body: payload, conn: conn, limit: clamped)
  }

  public func searchImmich(query: String, limit: Int = 25) async throws -> [NormalizedSourceRecord]
  {
    let clamped = max(1, min(limit, 50))
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return try await listImmich(limit: clamped) }
    let conn = try resolveConnection()
    var results: [NormalizedSourceRecord] = []
    var seen = Set<String>()
    var hadSuccess = false
    // Prefer newest matching locations, then semantic and filename matches.
    for field in ["state", "city", "country", "query", "originalFileName"] {
      if results.count >= clamped { break }
      try Task.checkCancellation()
      let path = field == "query" ? "/api/search/smart" : "/api/search/metadata"
      var payload: [String: Any] = [
        field: trimmed, "size": clamped, "withExif": true, "withPeople": true,
        "visibility": "timeline",
      ]
      if field != "query" && field != "originalFileName" { payload["order"] = "desc" }
      do {
        let found = try await search(path: path, body: payload, conn: conn, limit: clamped)
        hadSuccess = true
        for record in found where seen.insert(record.rawRecordKey).inserted {
          results.append(record)
        }
      } catch let error as MCPErrorPayload where error.code == .serviceUnavailable && hadSuccess {
        // A server without smart search may still support metadata search.
        continue
      }
    }
    try verify(conn.scope)
    return Array(results.prefix(clamped))
  }

  private func search(
    path: String, body: [String: Any], conn: ImmichReadConnection, limit: Int
  ) async throws -> [NormalizedSourceRecord] {
    let encoded: Data
    let data: Data
    do {
      let modern = try JSONSerialization.data(withJSONObject: body)
      data = try await send(path, body: modern, conn: conn)
      encoded = modern
    } catch SearchError.unsupportedFilter {
      // Pre-visibility Immich servers use these two filters. Recheck each
      // returned asset under the same policy, including explicit trash state.
      var legacy = body
      legacy.removeValue(forKey: "visibility")
      legacy["isArchived"] = false
      legacy["isVisible"] = true
      encoded = try JSONSerialization.data(withJSONObject: legacy)
      do {
        data = try await send(path, body: encoded, conn: conn)
      } catch SearchError.unsupportedFilter {
        throw MCPErrorPayload.serviceUnavailable()
      }
    }
    let assets = try Self.parseSearchAssetsResponse(data).prefix(limit)
    let expected = Set(assets)
    let scope = conn.scope
    if !expected.isEmpty {
      // Recheck the visible metadata as well as identity. Hidden people and
      // removed locations must disappear even if the asset stays on the timeline.
      MCPReadBudget.checks?.requireInput { [self] in
        let current = try resolveConnection(matching: scope)
        let response = try await send(path, body: encoded, conn: current)
        let allowed = try Self.parseSearchAssetsResponse(response)
        guard expected.isSubset(of: allowed) else { throw MCPErrorPayload.itemUnavailable() }
      }
    }
    return assets.map { Self.normalize(asset: $0, key: conn.recordKey($0.id)) }
  }

  private func resolveID(_ match: MCPRecordKeyMatch, conn: ImmichReadConnection) async throws
    -> String?
  {
    switch match {
    case .exact(let key): return conn.assetID(key)
    case .sha256Digest:
      let recent = try await listImmich(limit: 100)
      guard let key = recent.first(where: { match.matches($0.rawRecordKey) })?.rawRecordKey else {
        return nil
      }
      return conn.assetID(key)
    }
  }

  private func asset(_ id: String, conn: ImmichReadConnection) async throws -> ImmichAsset? {
    let data = try await send("/api/assets/\(id)", conn: conn)
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let asset = Self.parseAssetDict(obj), asset.id == id
    else { return nil }
    return asset
  }

  private func requireCurrent(_ item: ImmichAsset, scope: String) {
    MCPReadBudget.checks?.requireInput { [self] in
      let current = try resolveConnection(matching: scope)
      guard try await asset(item.id, conn: current) == item else {
        throw MCPErrorPayload.itemUnavailable()
      }
    }
  }

  public func readImmich(matching keyMatch: MCPRecordKeyMatch) async throws
    -> NormalizedSourceRecord?
  {
    let conn = try resolveConnection()
    guard let id = try await resolveID(keyMatch, conn: conn),
      let item = try await asset(id, conn: conn)
    else { return nil }
    requireCurrent(item, scope: conn.scope)
    return Self.normalize(asset: item, key: conn.recordKey(id))
  }

  public func loadImmichPreviewData(matching keyMatch: MCPRecordKeyMatch) async throws -> Data {
    let conn = try resolveConnection()
    guard let id = try await resolveID(keyMatch, conn: conn),
      let item = try await asset(id, conn: conn), item.type == "IMAGE"
    else { throw MCPErrorPayload.itemUnavailable() }
    let data = try await send("/api/assets/\(id)/thumbnail?size=preview", conn: conn)
    guard !data.isEmpty, try await asset(id, conn: conn) == item else {
      throw MCPErrorPayload.itemUnavailable()
    }
    requireCurrent(item, scope: conn.scope)
    return data
  }
}

extension LiveImmichSourceAdapter {
  private func resolvedDestination() -> DestinationConfig? {
    (try? configStore.load())?.assistantImmichDestination
  }

  func libraryScope() throws -> String { try resolveConnection().scope }

  private func resolveConnection(matching expected: String? = nil) throws -> ImmichReadConnection {
    guard let config = try? configStore.load() else { throw MCPErrorPayload.sourceDenied() }
    let connection = try ImmichReadConnection(
      config: config, provider: credentialProvider,
      preferred: lock.withLock { cachedWorkingBaseURL })
    let pageScope = ImmichReadConnection.pageScope
    guard expected == nil || expected == connection.scope,
      pageScope == nil || pageScope == connection.scope
    else { throw MCPErrorPayload.consentChanged() }
    return connection
  }

  private func verify(_ scope: String) throws {
    try Task.checkCancellation()
    if let deadline = MCPReadBudget.deadline, ContinuousClock.now >= deadline {
      throw MCPErrorPayload.serviceUnavailable()
    }
    _ = try resolveConnection(matching: scope)
  }

  private enum SearchError: Error { case unsupportedFilter }

  private func send(_ path: String, body: Data? = nil, conn: ImmichReadConnection) async throws
    -> Data
  {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 8
    config.timeoutIntervalForResource = 10
    config.urlCache = nil
    config.httpShouldSetCookies = false
    config.urlCredentialStorage = nil
    let session = URLSession(
      configuration: config,
      delegate: ImmichReadDelegate(allowSelfSignedTLS: conn.allowSelfSignedTLS), delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    for base in conn.baseURLs {
      try verify(conn.scope)
      guard let url = URL(string: "\(base)\(path)") else { continue }
      var request = URLRequest(url: url)
      if let body {
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = body
      }
      request.setValue(conn.apiKey, forHTTPHeaderField: "x-api-key")
      do {
        let (data, response) = try await session.data(for: request)
        try verify(conn.scope)
        guard let http = response as? HTTPURLResponse else { continue }
        switch http.statusCode {
        case 200..<300:
          guard data.count <= 10 << 20 else { throw MCPErrorPayload.resultTooLarge() }
          lock.withLock { cachedWorkingBaseURL = base }
          return data
        case 400 where body != nil: throw SearchError.unsupportedFilter
        case 401, 403: throw MCPErrorPayload.tccRequired()
        case 404 where body == nil: throw MCPErrorPayload.itemUnavailable()
        case 300..<400: throw MCPErrorPayload.sourceDenied()
        default: continue
        }
      } catch let error as SearchError {
        throw error
      } catch let error as MCPErrorPayload {
        throw error
      } catch {
        try Task.checkCancellation()
      }
    }
    throw MCPErrorPayload.serviceUnavailable()
  }
}

extension LiveImmichSourceAdapter {
  private struct ImmichAsset: Hashable, Sendable {
    let version: String
    let id: String
    let type: String
    let originalFileName: String
    let fileCreatedAt: Date?
    let isFavorite: Bool
    let isLivePhoto: Bool
    let width: Int
    let height: Int
    let latitude: Double?
    let longitude: Double?
    let city: String?
    let state: String?
    let country: String?
    let make: String?
    let model: String?
    let description: String?
    let people: [String]
  }

  private static func parseSearchAssetsResponse(_ data: Data) throws -> [ImmichAsset] {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw MCPErrorPayload.serviceUnavailable()
    }
    let items: [[String: Any]]
    if let assetsObj = root["assets"] as? [String: Any],
      let arr = assetsObj["items"] as? [[String: Any]]
    {
      items = arr
    } else if let arr = root["items"] as? [[String: Any]] {
      items = arr
    } else {
      throw MCPErrorPayload.serviceUnavailable()
    }
    guard items.count <= 100 else { throw MCPErrorPayload.resultTooLarge() }
    let groups = Dictionary(grouping: items) { ($0["id"] as? String)?.lowercased() }
    return items.compactMap { item in
      guard let id = item["id"] as? String, groups[id.lowercased()]?.count == 1 else { return nil }
      return parseAssetDict(item)
    }
  }

  private static func parseAssetDict(_ dict: [String: Any]) -> ImmichAsset? {
    guard ImmichAssetPrivacy.eligible(dict), let id = dict["id"] as? String,
      let type = dict["type"] as? String
    else { return nil }
    let filename = ImmichAssetPrivacy.text(dict["originalFileName"] as? String) ?? "Immich Asset"
    let isFav = dict["isFavorite"] as? Bool ?? false
    let isLive = (dict["livePhotoVideoId"] as? String)?.isEmpty == false

    let exif = dict["exifInfo"] as? [String: Any] ?? [:]
    let dateStr =
      (exif["dateTimeOriginal"] as? String)
      ?? (dict["fileCreatedAt"] as? String)
      ?? (dict["localDateTime"] as? String)
    let createdAt = dateStr.flatMap(parseISO8601Date)

    let width = max(1, (exif["exifImageWidth"] as? NSNumber)?.intValue ?? 1)
    let height = max(1, (exif["exifImageHeight"] as? NSNumber)?.intValue ?? 1)
    let lat = (exif["latitude"] as? NSNumber)?.doubleValue
    let lon = (exif["longitude"] as? NSNumber)?.doubleValue
    let city = ImmichAssetPrivacy.text(exif["city"] as? String)
    let state = ImmichAssetPrivacy.text(exif["state"] as? String)
    let country = ImmichAssetPrivacy.text(exif["country"] as? String)
    let make = ImmichAssetPrivacy.text(exif["make"] as? String)
    let model = ImmichAssetPrivacy.text(exif["model"] as? String)
    let desc = ImmichAssetPrivacy.text(exif["description"] as? String)

    let people = (dict["people"] as? [[String: Any]] ?? [])
      .prefix(24).compactMap(ImmichAssetPrivacy.personName)

    // A replaced file can keep its UUID and even its visible title.
    let version = ReaderPrivacy.key(
      dict["checksum"] as? String ?? "", dict["updatedAt"] as? String ?? "",
      dict["thumbhash"] as? String ?? "")
    return ImmichAsset(
      version: version,
      id: id.lowercased(),
      type: type,
      originalFileName: filename.isEmpty ? "Immich Asset" : filename,
      fileCreatedAt: createdAt,
      isFavorite: isFav,
      isLivePhoto: isLive,
      width: width,
      height: height,
      latitude: lat,
      longitude: lon,
      city: (city?.isEmpty == false) ? city : nil,
      state: (state?.isEmpty == false) ? state : nil,
      country: (country?.isEmpty == false) ? country : nil,
      make: (make?.isEmpty == false) ? make : nil,
      model: (model?.isEmpty == false) ? model : nil,
      description: (desc?.isEmpty == false) ? desc : nil,
      people: Array(Set(people)).sorted()
    )
  }

  private static func parseISO8601Date(_ raw: String) -> Date? {
    let f1 = ISO8601DateFormatter()
    f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = f1.date(from: raw) { return d }
    let f2 = ISO8601DateFormatter()
    f2.formatOptions = [.withInternetDateTime]
    return f2.date(from: raw)
  }

  private static func normalize(
    asset: ImmichAsset,
    key: String
  ) -> NormalizedSourceRecord {
    let mediaType: MCPPhotoMediaType
    if asset.type == "VIDEO" {
      mediaType = .video
    } else if asset.isLivePhoto {
      mediaType = .live
    } else {
      mediaType = .image
    }

    var parts: [String] = []
    if let desc = asset.description { parts.append(desc) }
    parts.append("\(mediaType.rawValue) (\(asset.width)x\(asset.height))")
    if asset.isFavorite { parts.append("favorite") }
    let place = [asset.city, asset.state, asset.country].compactMap { $0 }.joined(separator: ", ")
    if !place.isEmpty { parts.append(place) }
    if let lat = asset.latitude, let lon = asset.longitude {
      parts.append(String(format: "GPS: %.5f, %.5f", lat, lon))
    }
    if !asset.people.isEmpty {
      parts.append("People: \(asset.people.joined(separator: ", "))")
    }
    let camera = [asset.make, asset.model].compactMap { $0 }.joined(separator: " ")
    if !camera.isEmpty { parts.append(camera) }

    let snippet = parts.joined(separator: " • ")
    var searchFields = [asset.originalFileName, snippet, place, camera]
    searchFields.append(contentsOf: asset.people)

    return NormalizedSourceRecord(
      source: .immich,
      rawRecordKey: key,
      timestamp: asset.fileCreatedAt,
      title: asset.originalFileName,
      snippet: snippet,
      hasPreview: mediaType != .video,
      searchableFields: searchFields,
      payload: .photo(
        mediaType: mediaType,
        width: asset.width,
        height: asset.height,
        albumNames: place.isEmpty ? [] : [place]
      )
    )
  }
}
