import Foundation

@testable import PhotosRelayCore
@testable import RelayCore

actor MockImmichServer: HTTPTransport {
  struct StoredAsset {
    let id: String
    let checksum: String?
    var description: String?
    var isFavorite: Bool
    var latitude: Double?
    var longitude: Double?
    var dateTimeOriginal: String?
    var livePhotoVideoId: String?
    var sidecarFilename: String?
    var binaryData: Data
    var isTrashed: Bool = false
  }

  private var unavailableHosts: Set<String> = []
  private var gateway503Hosts: Set<String> = []
  private var forceUnauthorized = false
  private var validAPIKey = "test-immich-key"

  var pingHosts: [String] = []
  var uploadCalls: [(filename: String, livePhotoVideoId: String?, hasSidecar: Bool)] = []
  var metadataUpdates: [(assetID: String, description: String?, isFavorite: Bool?)] = []
  var stacksCreated: [[String]] = []
  var albumAssetsAdded: [String: [String]] = [:]
  var tagAssetsAdded: [String: [String]] = [:]
  var faceReassignments: [(faceID: String, personID: String)] = []
  var manualFacesCreated: [(assetID: String, personID: String, x: Int, y: Int, w: Int, h: Int)] =
    []

  private var assetsByID: [String: StoredAsset] = [:]
  private var assetIDByChecksum: [String: String] = [:]
  private var albumsByID: [String: ImmichRemoteAlbum] = [:]
  private var tagsByName: [String: ImmichRemoteTag] = [:]
  private var peopleByID: [String: ImmichRemotePerson] = [:]
  private var facesByAssetID: [String: [ImmichRemoteFace]] = [:]
  private var nextID = 1

  func firstAsset() -> StoredAsset? { assetsByID.values.first }

  func setUnavailableHosts(_ hosts: Set<String>) {
    unavailableHosts = hosts
  }

  func setGateway503Hosts(_ hosts: Set<String>) {
    gateway503Hosts = hosts
  }

  func setForceUnauthorized(_ flag: Bool) {
    forceUnauthorized = flag
  }

  func seedPreexistingMLFace(assetID: String, face: ImmichRemoteFace) {
    facesByAssetID[assetID, default: []].append(face)
  }

  func markAssetTrashed(_ assetID: String) {
    assetsByID[assetID]?.isTrashed = true
  }

  func send(_ request: URLRequest) async throws -> HTTPResponseData {
    guard let url = request.url, let host = url.host else {
      return HTTPResponseData(statusCode: 400)
    }
    if unavailableHosts.contains(host) {
      throw URLError(.cannotConnectToHost)
    }
    if gateway503Hosts.contains(host) {
      return HTTPResponseData(statusCode: 503, body: Data("Service Unavailable".utf8))
    }
    if forceUnauthorized || request.value(forHTTPHeaderField: "x-api-key") != validAPIKey {
      return HTTPResponseData(
        statusCode: 401,
        body: Data(
          #"{"message":"Missing required permission: asset.upload","error":"Unauthorized"}"#.utf8
        )
      )
    }

    let method = (request.httpMethod ?? "GET").uppercased()
    let path = url.path

    if method == "GET" && path == "/api/server/ping" {
      pingHosts.append(host)
      return HTTPResponseData(statusCode: 200, body: Data(#"{"res":"pong"}"#.utf8))
    }

    if method == "GET" && path == "/api/users/me" {
      return HTTPResponseData(
        statusCode: 200, body: Data(#"{"email":"archiver@example.com","name":"Archiver"}"#.utf8))
    }

    if method == "POST" && path == "/api/assets/bulk-upload-check" {
      let json =
        try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      let items = json?["assets"] as? [[String: Any]] ?? []
      var results: [[String: Any]] = []
      for item in items {
        let cid = item["id"] as? String ?? ""
        let csum = item["checksum"] as? String ?? ""
        if let existing = assetIDByChecksum[csum] {
          results.append([
            "id": cid, "action": "reject", "reason": "duplicate", "assetId": existing,
          ])
        } else {
          results.append(["id": cid, "action": "accept"])
        }
      }
      let out = try JSONSerialization.data(withJSONObject: ["results": results])
      return HTTPResponseData(statusCode: 200, body: out)
    }

    if method == "POST" && path == "/api/assets" {
      let body = request.httpBody ?? Data()
      let (filename, liveID, mediaData, sidecarName) = parseMultipartAsset(
        body: body, contentType: request.value(forHTTPHeaderField: "Content-Type") ?? "")
      let id = "immich-asset-\(nextID)"
      nextID += 1
      let csum = DigestUtils.sha1Base64(data: mediaData)
      assetIDByChecksum[csum] = id
      assetsByID[id] = StoredAsset(
        id: id,
        checksum: csum,
        isFavorite: false,
        livePhotoVideoId: liveID,
        sidecarFilename: sidecarName,
        binaryData: mediaData
      )
      uploadCalls.append(
        (filename: filename, livePhotoVideoId: liveID, hasSidecar: sidecarName != nil))
      let out = try JSONSerialization.data(withJSONObject: ["id": id, "status": "created"])
      return HTTPResponseData(statusCode: 201, body: out)
    }

    if method == "PUT" && path.hasPrefix("/api/assets/") {
      let id = String(path.dropFirst("/api/assets/".count))
      guard assetsByID[id] != nil else { return HTTPResponseData(statusCode: 404) }
      let json =
        try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      let desc = json?["description"] as? String
      let fav = json?["isFavorite"] as? Bool
      assetsByID[id]?.description = desc
      if let fav { assetsByID[id]?.isFavorite = fav }
      assetsByID[id]?.latitude = json?["latitude"] as? Double
      assetsByID[id]?.longitude = json?["longitude"] as? Double
      assetsByID[id]?.dateTimeOriginal = json?["dateTimeOriginal"] as? String
      metadataUpdates.append((assetID: id, description: desc, isFavorite: fav))
      return HTTPResponseData(statusCode: 200, body: Data(#"{"id":"\#(id)"}"#.utf8))
    }

    if method == "GET" && path.hasPrefix("/api/assets/") && path.hasSuffix("/original") {
      let trimmed = path.dropFirst("/api/assets/".count).dropLast("/original".count)
      guard let asset = assetsByID[String(trimmed)] else {
        return HTTPResponseData(statusCode: 404)
      }
      return HTTPResponseData(statusCode: 200, body: asset.binaryData)
    }

    if method == "GET" && path.hasPrefix("/api/assets/") {
      let id = String(path.dropFirst("/api/assets/".count))
      guard let asset = assetsByID[id] else { return HTTPResponseData(statusCode: 404) }
      let out = try JSONSerialization.data(withJSONObject: [
        "id": asset.id, "isTrashed": asset.isTrashed,
      ])
      return HTTPResponseData(statusCode: 200, body: out)
    }

    if method == "POST" && path == "/api/stacks" {
      let json =
        try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      let ids = json?["assetIds"] as? [String] ?? []
      stacksCreated.append(ids)
      return HTTPResponseData(statusCode: 201, body: Data(#"{"id":"stack-1"}"#.utf8))
    }

    if method == "GET" && path == "/api/albums" {
      let data = try JSONEncoder().encode(Array(albumsByID.values))
      return HTTPResponseData(statusCode: 200, body: data)
    }

    if method == "POST" && path == "/api/albums" {
      let json =
        try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      let name = json?["albumName"] as? String ?? "Album"
      let ids = json?["assetIds"] as? [String] ?? []
      let id = "alb-\(nextID)"
      nextID += 1
      albumsByID[id] = ImmichRemoteAlbum(
        id: id, albumName: name, assetCount: ids.count, assets: nil)
      albumAssetsAdded[name, default: []].append(contentsOf: ids)
      let data = try JSONEncoder().encode(albumsByID[id]!)
      return HTTPResponseData(statusCode: 201, body: data)
    }

    if method == "PUT" && path.hasPrefix("/api/albums/") && path.hasSuffix("/assets") {
      let id = String(path.dropFirst("/api/albums/".count).dropLast("/assets".count))
      let json =
        try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      let ids = json?["ids"] as? [String] ?? []
      if let alb = albumsByID[id] {
        albumAssetsAdded[alb.albumName, default: []].append(contentsOf: ids)
      }
      return HTTPResponseData(statusCode: 200, body: Data("[]".utf8))
    }

    if method == "GET" && path == "/api/tags" {
      let data = try JSONEncoder().encode(Array(tagsByName.values))
      return HTTPResponseData(statusCode: 200, body: data)
    }

    if method == "POST" && path == "/api/tags" {
      let json =
        try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      let name = json?["name"] as? String ?? "tag"
      let id = "tag-\(nextID)"
      nextID += 1
      let tag = ImmichRemoteTag(id: id, name: name, value: name)
      tagsByName[name.lowercased()] = tag
      return HTTPResponseData(statusCode: 201, body: try JSONEncoder().encode(tag))
    }

    if method == "PUT" && path.hasPrefix("/api/tags/") && path.hasSuffix("/assets") {
      let id = String(path.dropFirst("/api/tags/".count).dropLast("/assets".count))
      let json =
        try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      let ids = json?["ids"] as? [String] ?? []
      tagAssetsAdded[id, default: []].append(contentsOf: ids)
      return HTTPResponseData(statusCode: 200, body: Data("[]".utf8))
    }

    if method == "GET" && path == "/api/people" {
      let out = try JSONEncoder().encode(["people": Array(peopleByID.values)])
      return HTTPResponseData(statusCode: 200, body: out)
    }

    if method == "POST" && path == "/api/people" {
      let json =
        try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      let name = json?["name"] as? String ?? "Unknown"
      let id = "person-\(nextID)"
      nextID += 1
      let person = ImmichRemotePerson(id: id, name: name)
      peopleByID[id] = person
      return HTTPResponseData(statusCode: 201, body: try JSONEncoder().encode(person))
    }

    if method == "GET" && path == "/api/faces" {
      let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
      let assetID = comps?.queryItems?.first(where: { $0.name == "id" })?.value ?? ""
      let faces = facesByAssetID[assetID] ?? []
      return HTTPResponseData(statusCode: 200, body: try JSONEncoder().encode(faces))
    }

    if method == "PUT" && path.hasPrefix("/api/faces/") {
      let faceID = String(path.dropFirst("/api/faces/".count))
      let json =
        try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      let personID = json?["id"] as? String ?? ""
      faceReassignments.append((faceID: faceID, personID: personID))
      return HTTPResponseData(statusCode: 200, body: Data("{}".utf8))
    }

    if method == "POST" && path == "/api/faces" {
      let json =
        try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      manualFacesCreated.append(
        (
          assetID: json?["assetId"] as? String ?? "",
          personID: json?["personId"] as? String ?? "",
          x: json?["x"] as? Int ?? 0,
          y: json?["y"] as? Int ?? 0,
          w: json?["width"] as? Int ?? 0,
          h: json?["height"] as? Int ?? 0
        ))
      return HTTPResponseData(statusCode: 201, body: Data("{}".utf8))
    }

    return HTTPResponseData(statusCode: 404)
  }

  private func parseMultipartAsset(body: Data, contentType: String) -> (
    filename: String, livePhotoVideoId: String?, mediaData: Data, sidecarFilename: String?
  ) {
    let raw = String(decoding: body, as: UTF8.self)
    var filename = "asset.bin"
    var liveID: String?
    var sidecarName: String?

    if let r = raw.range(of: "name=\"assetData\"; filename=\""),
      let end = raw[r.upperBound...].range(of: "\"")
    {
      filename = String(raw[r.upperBound..<end.lowerBound])
    }
    if let r = raw.range(of: "name=\"sidecarData\"; filename=\""),
      let end = raw[r.upperBound...].range(of: "\"")
    {
      sidecarName = String(raw[r.upperBound..<end.lowerBound])
    }
    if let r = raw.range(of: "name=\"livePhotoVideoId\"\r\n\r\n"),
      let end = raw[r.upperBound...].range(of: "\r\n")
    {
      liveID = String(raw[r.upperBound..<end.lowerBound])
    }

    // Extract first assetData binary payload roughly between header and next boundary
    var extracted = Data(filename.utf8)
    if let markerRange = body.range(of: Data("name=\"assetData\"; filename=\"".utf8)),
      let hdrEnd = body.range(
        of: Data("\r\n\r\n".utf8), in: markerRange.upperBound..<body.endIndex),
      let nextBoundary = body.range(
        of: Data("\r\n------MacRelayImmich".utf8), in: hdrEnd.upperBound..<body.endIndex)
    {
      extracted = body[hdrEnd.upperBound..<nextBoundary.lowerBound]
    }
    return (filename, liveID, extracted, sidecarName)
  }
}
