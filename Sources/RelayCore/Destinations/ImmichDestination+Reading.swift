import Foundation

private struct ImmichSearchMetadataResponse: Decodable {
  struct AssetsPage: Decodable {
    let items: [ImmichRemoteAsset]
  }
  let assets: AssetsPage
}

extension ImmichDestination {
  public func readLatestPointer(relativeAssetDir: String) async throws -> LatestPointer? {
    guard let entry = indexedAsset(forRelativeDir: relativeAssetDir) else { return nil }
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
    guard let entry = indexedAsset(forRelativeDir: relativeAssetDir) else {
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

  public func restoreRevision(relativeAssetDir: String, revisionName: String, to localDir: URL)
    async throws
  {
    guard let entry = indexedAsset(forRelativeDir: relativeAssetDir),
      entry.revisionName == revisionName
    else {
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
    if var manifest = entry.manifest {
      // Immich restores only the original and this manifest, without the upload XMP.
      manifest.sourceNotice = SourceNotice.text(for: "immich")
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
}
