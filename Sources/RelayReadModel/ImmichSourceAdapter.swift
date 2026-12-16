import Foundation
import RelayCore

public protocol ImmichSourceReading: Sendable {
  func isConfigured() async -> Bool
  func listImmich(limit: Int) async throws -> [NormalizedSourceRecord]
  func searchImmich(query: String, limit: Int) async throws -> [NormalizedSourceRecord]
  func readImmich(matching keyMatch: MCPRecordKeyMatch) async throws -> NormalizedSourceRecord?
  func loadImmichPreviewData(matching keyMatch: MCPRecordKeyMatch) async throws -> Data
}

public struct DisabledImmichSourceAdapter: ImmichSourceReading {
  public init() {}
  public func isConfigured() async -> Bool { false }
  public func listImmich(limit: Int) async throws -> [NormalizedSourceRecord] { [] }
  public func searchImmich(query: String, limit: Int) async throws -> [NormalizedSourceRecord] { [] }
  public func readImmich(matching keyMatch: MCPRecordKeyMatch) async throws
    -> NormalizedSourceRecord?
  {
    nil
  }
  public func loadImmichPreviewData(matching keyMatch: MCPRecordKeyMatch) async throws -> Data {
    throw MCPErrorPayload.itemUnavailable()
  }
}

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
      "isTrashed": false,
      "isArchived": false,
    ]
    let data = try await sendJSONRequest(
      method: "POST",
      path: "/api/search/metadata",
      body: payload,
      conn: conn
    )
    let assets = Self.parseSearchAssetsResponse(data)
    return assets.compactMap { Self.normalize(asset: $0) }
  }

  public func searchImmich(query: String, limit: Int = 25) async throws -> [NormalizedSourceRecord]
  {
    let conn = try resolveConnection()
    let clamped = max(1, min(limit, 50))
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      return try await listImmich(limit: clamped)
    }

    var results: [NormalizedSourceRecord] = []
    var seen = Set<String>()
    var hadSuccess = false
    var lastError: Error?

    // 1. Reverse-chronological EXIF location metadata queries (state, city, country)
    // so geographic questions like "when did I last take pictures in Oregon?" return
    // exact newest matching photos first.
    for locationField in ["state", "city", "country"] where results.count < clamped {
      let locPayload: [String: Any] = [
        locationField: trimmed,
        "order": "desc",
        "size": clamped,
        "withExif": true,
        "withPeople": true,
        "isTrashed": false,
      ]
      do {
        let locData = try await sendJSONRequest(
          method: "POST",
          path: "/api/search/metadata",
          body: locPayload,
          conn: conn
        )
        hadSuccess = true
        for asset in Self.parseSearchAssetsResponse(locData) {
          guard seen.insert(asset.id).inserted else { continue }
          if let rec = Self.normalize(asset: asset, semanticQueryHint: trimmed) {
            results.append(rec)
          }
        }
      } catch {
        lastError = error
        // If the server itself is unreachable on the first attempt, stop retrying extra queries.
        if !hadSuccess { break }
      }
    }

    // 2. Immich CLIP Smart Search (semantic visual + scene + OCR search across the entire archive)
    if results.count < clamped && (hadSuccess || lastError == nil) {
      let smartPayload: [String: Any] = [
        "query": trimmed,
        "size": clamped,
        "withExif": true,
        "withPeople": true,
        "isTrashed": false,
      ]
      do {
        let smartData = try await sendJSONRequest(
          method: "POST",
          path: "/api/search/smart",
          body: smartPayload,
          conn: conn
        )
        hadSuccess = true
        for asset in Self.parseSearchAssetsResponse(smartData) {
          guard seen.insert(asset.id).inserted else { continue }
          if let rec = Self.normalize(asset: asset, semanticQueryHint: trimmed) {
            results.append(rec)
          }
        }
      } catch {
        lastError = error
      }
    }

    // 3. Also run metadata search by original filename for exact filename queries
    if results.count < clamped && hadSuccess {
      let metaPayload: [String: Any] = [
        "originalFileName": trimmed,
        "size": clamped,
        "withExif": true,
        "withPeople": true,
        "isTrashed": false,
      ]
      if let metaData = try? await sendJSONRequest(
        method: "POST",
        path: "/api/search/metadata",
        body: metaPayload,
        conn: conn
      ) {
        for asset in Self.parseSearchAssetsResponse(metaData) {
          guard seen.insert(asset.id).inserted else { continue }
          if let rec = Self.normalize(asset: asset, semanticQueryHint: trimmed) {
            results.append(rec)
          }
        }
      }
    }

    if !hadSuccess, let lastError {
      throw lastError
    }

    return Array(results.prefix(clamped))
  }

  public func readImmich(matching keyMatch: MCPRecordKeyMatch) async throws
    -> NormalizedSourceRecord?
  {
    let conn = try resolveConnection()
    if case .exact(let assetID) = keyMatch {
      let data = try await sendGETRequest(path: "/api/assets/\(assetID)", conn: conn)
      guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let asset = Self.parseAssetDict(obj)
      else {
        return nil
      }
      return Self.normalize(asset: asset)
    }
    let recent = try await listImmich(limit: 100)
    return recent.first(where: { keyMatch.matches($0.rawRecordKey) })
  }

  public func loadImmichPreviewData(matching keyMatch: MCPRecordKeyMatch) async throws -> Data {
    let conn = try resolveConnection()
    let assetID: String
    switch keyMatch {
    case .exact(let id):
      assetID = id
    case .sha256Digest:
      let recent = try await listImmich(limit: 100)
      guard let match = recent.first(where: { keyMatch.matches($0.rawRecordKey) }) else {
        throw MCPErrorPayload.itemUnavailable()
      }
      assetID = match.rawRecordKey
    }

    let data = try await sendGETRequest(
      path: "/api/assets/\(assetID)/thumbnail?size=preview",
      conn: conn
    )
    guard !data.isEmpty else {
      throw MCPErrorPayload.itemUnavailable()
    }
    return data
  }

  // MARK: - Connection & HTTP Helpers

  private struct ImmichConnection {
    let baseURLs: [String]
    let apiKey: String
    let allowSelfSignedTLS: Bool
  }

  private func resolvedDestination() -> DestinationConfig? {
    guard let cfg = try? configStore.load() else { return nil }
    let immichDests = cfg.destinations.filter {
      $0.kind == .immich && $0.enabled && !$0.immichEndpoints.isEmpty
    }
    if let primaryID = cfg.photos.primaryDestinationID,
      let primary = immichDests.first(where: { $0.id == primaryID })
    {
      return primary
    }
    return immichDests.first
  }

  private func resolveConnection() throws -> ImmichConnection {
    guard let dest = resolvedDestination() else {
      throw MCPErrorPayload.sourceDenied()
    }
    guard let apiKey = try? credentialProvider.loadAPIKey(account: dest.keychainAccount),
      !apiKey.isEmpty
    else {
      throw MCPErrorPayload.tccRequired()
    }
    let normalized = dest.immichEndpoints
      .map { ImmichDestination.normalizeServerURL($0.shareURL) }
      .filter { !$0.isEmpty }
    guard !normalized.isEmpty else {
      throw MCPErrorPayload.sourceDenied()
    }
    var ordered = normalized
    let cached = lock.withLock { cachedWorkingBaseURL }
    if let cached, let idx = ordered.firstIndex(of: cached), idx > 0 {
      ordered.remove(at: idx)
      ordered.insert(cached, at: 0)
    }
    return ImmichConnection(
      baseURLs: ordered,
      apiKey: apiKey,
      allowSelfSignedTLS: dest.immichAllowSelfSignedTLS
    )
  }

  private func makeSession(allowSelfSignedTLS: Bool) -> URLSession {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.timeoutIntervalForRequest = 8
    cfg.timeoutIntervalForResource = 10
    if allowSelfSignedTLS {
      return URLSession(
        configuration: cfg,
        delegate: ImmichMCPInsecureTLSDelegate.shared,
        delegateQueue: nil
      )
    }
    return URLSession(configuration: cfg)
  }

  private func sendJSONRequest(
    method: String,
    path: String,
    body: [String: Any],
    conn: ImmichConnection
  ) async throws -> Data {
    let bodyData = try JSONSerialization.data(withJSONObject: body)
    let session = makeSession(allowSelfSignedTLS: conn.allowSelfSignedTLS)
    defer { session.invalidateAndCancel() }

    var lastError: Error = MCPErrorPayload.serviceUnavailable()
    for base in conn.baseURLs {
      guard let url = URL(string: "\(base)\(path)") else { continue }
      var req = URLRequest(url: url)
      req.httpMethod = method
      req.setValue("application/json", forHTTPHeaderField: "Content-Type")
      req.setValue("application/json", forHTTPHeaderField: "Accept")
      req.setValue(conn.apiKey, forHTTPHeaderField: "x-api-key")
      req.httpBody = bodyData
      do {
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { continue }
        if (200..<300).contains(http.statusCode) {
          lock.withLock { cachedWorkingBaseURL = base }
          return data
        }
        if http.statusCode == 401 || http.statusCode == 403 {
          throw MCPErrorPayload.tccRequired()
        }
      } catch let err as MCPErrorPayload {
        throw err
      } catch {
        lastError = error
      }
    }
    _ = lastError
    throw MCPErrorPayload.serviceUnavailable()
  }

  private func sendGETRequest(path: String, conn: ImmichConnection) async throws -> Data {
    let session = makeSession(allowSelfSignedTLS: conn.allowSelfSignedTLS)
    defer { session.invalidateAndCancel() }

    for base in conn.baseURLs {
      guard let url = URL(string: "\(base)\(path)") else { continue }
      var req = URLRequest(url: url)
      req.httpMethod = "GET"
      req.setValue(conn.apiKey, forHTTPHeaderField: "x-api-key")
      do {
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { continue }
        if (200..<300).contains(http.statusCode) {
          lock.withLock { cachedWorkingBaseURL = base }
          return data
        }
        if http.statusCode == 404 {
          throw MCPErrorPayload.itemUnavailable()
        }
        if http.statusCode == 401 || http.statusCode == 403 {
          throw MCPErrorPayload.tccRequired()
        }
      } catch let err as MCPErrorPayload {
        throw err
      } catch {
        continue
      }
    }
    throw MCPErrorPayload.serviceUnavailable()
  }

  // MARK: - DTO Parsing & Normalization

  private struct ImmichAsset {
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

  private static func parseSearchAssetsResponse(_ data: Data) -> [ImmichAsset] {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return []
    }
    let items: [[String: Any]]
    if let assetsObj = root["assets"] as? [String: Any],
      let arr = assetsObj["items"] as? [[String: Any]]
    {
      items = arr
    } else if let arr = root["items"] as? [[String: Any]] {
      items = arr
    } else {
      return []
    }
    return items.compactMap(parseAssetDict)
  }

  private static func parseAssetDict(_ dict: [String: Any]) -> ImmichAsset? {
    guard let id = dict["id"] as? String, !id.isEmpty else { return nil }
    let type = (dict["type"] as? String ?? "IMAGE").uppercased()
    let filename = (dict["originalFileName"] as? String)?.trimmingCharacters(
      in: .whitespacesAndNewlines) ?? "Immich Asset"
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
    let city = (exif["city"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let state = (exif["state"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let country = (exif["country"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let make = (exif["make"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let model = (exif["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let desc = (exif["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

    var people: [String] = []
    if let pArr = dict["people"] as? [[String: Any]] {
      for p in pArr {
        if let name = (p["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
          !name.isEmpty
        {
          people.append(name)
        }
      }
    }

    return ImmichAsset(
      id: id,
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
    semanticQueryHint: String? = nil
  ) -> NormalizedSourceRecord? {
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
    if let hint = semanticQueryHint, !hint.isEmpty {
      searchFields.append(hint)
    }

    return NormalizedSourceRecord(
      source: .immich,
      rawRecordKey: asset.id,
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

private final class ImmichMCPInsecureTLSDelegate: NSObject, URLSessionDelegate, @unchecked Sendable
{
  static let shared = ImmichMCPInsecureTLSDelegate()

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
