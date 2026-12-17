import Foundation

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

extension ImmichDestination {
  public func publishRevision(
    _ staged: StagedRevision,
    relativeAssetDir: String,
    intentID: String,
    journal: PublicationJournal?,
    faultInjector: FaultInjector?
  ) async throws -> PublishOutcome {
    if let faultInjector, await faultInjector.simulateSMBOffline {
      resetActiveEndpoint()
      throw DestinationError.offline("Simulated Immich server offline (\(name))")
    }

    if let journal {
      try? journal.updateState(intentID: intentID, state: .uploading)
    }

    if let faultInjector, await faultInjector.crashBeforePublish {
      throw SimulatedFaultError.beforePublish(intentID: intentID)
    }

    if let existing = indexedAsset(forRelativeDir: relativeAssetDir),
      existing.revisionFingerprint == staged.fingerprint,
      let ver = try? await verifyRevision(
        relativeAssetDir: relativeAssetDir, revisionName: staged.revisionName),
      ver.verified
    {
      return .alreadyPresentIdentical(revisionName: staged.revisionName)
    }

    if let faultInjector, await faultInjector.consumeSMBMidCopyFailure() {
      resetActiveEndpoint()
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
        let previous = indexedAsset(forRelativeDir: relativeAssetDir),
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
    try recordExternalIndexUpdate(entry)

    return .published(revisionName: staged.revisionName, verifiedAt: Date())
  }
}

extension ImmichDestination {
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

    // Companions and a primary without an XMP file receive only the notice.
    // Never copy captions, location or face metadata across distinct assets.
    if let sidecarXMP = sidecarXMP ?? PhotoSourceXMP.noticeOnly {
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
}
