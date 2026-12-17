import Foundation

extension LiveReadModelService {
  public func previewPhoto(
    id: String,
    caller: MCPCallerKind
  ) async throws -> MCPPhotoPreview {
    try await previewPhoto(source: .photos, id: id, caller: caller)
  }

  public func previewPhoto(
    source: MCPSource,
    id: String,
    caller: MCPCallerKind
  ) async throws -> MCPPhotoPreview {
    guard source == .photos || source == .immich else { throw MCPErrorPayload.previewBlocked() }
    let targetSource = source
    let policy = try await enforcePreviewAccess(caller: caller, source: targetSource)
    let decodedID = try decodeItemID(
      id,
      expectedSource: targetSource,
      caller: caller,
      policy: policy
    )

    let sanitized: SanitizedJPEGPreview
    if targetSource == .photos, let live = photos as? PhotosSourceAdapter {
      let checked = try await live.checkedStill(matching: decodedID.keyMatch)
      sanitized = try PhotoPreviewSanitizer.sanitizeStillImage(
        data: checked.data, photoVersion: checked.record.photoVersion)
      try await live.requireCurrent([checked.record])
    } else {
      let data: Data
      if targetSource == .immich {
        data = try await immich.loadImmichPreviewData(matching: decodedID.keyMatch)
      } else {
        data = try await photos.loadLocalStillImageData(matching: decodedID.keyMatch)
      }
      sanitized = try PhotoPreviewSanitizer.sanitizeStillImage(data: data)
    }

    try await reverifyAccess(
      source: targetSource, caller: caller, expectedPolicy: policy,
      requirePreview: true)

    return MCPPhotoPreview(
      id: id,
      mimeType: "image/jpeg",
      width: sanitized.width,
      height: sanitized.height,
      bytes: sanitized.data.count,
      base64Data: sanitized.data.base64EncodedString()
    )
  }

  public func contactSheetPhotos(
    source: MCPSource = .photos,
    ids: [String]?,
    limit: Int,
    caller: MCPCallerKind
  ) async throws -> MCPPhotoContactSheet {
    guard source == .photos || source == .immich else { throw MCPErrorPayload.previewBlocked() }
    let targetSource = source
    let policy = try await enforcePreviewAccess(caller: caller, source: targetSource)
    let clampedLimit = max(1, min(limit, 9))

    var selected: [(id: String, keyMatch: MCPRecordKeyMatch, record: NormalizedSourceRecord)] = []
    if let ids, !ids.isEmpty {
      for rawID in ids.prefix(clampedLimit) {
        let decoded = try decodeItemID(
          rawID,
          expectedSource: targetSource,
          caller: caller,
          policy: policy
        )
        let rec: NormalizedSourceRecord?
        if targetSource == .immich {
          rec = try await immich.readImmich(matching: decoded.keyMatch)
        } else {
          rec = try await photos.readPhoto(matching: decoded.keyMatch)
        }
        if let rec {
          selected.append((id: rawID, keyMatch: decoded.keyMatch, record: rec))
        }
      }
    } else {
      let recent: [NormalizedSourceRecord]
      if targetSource == .immich {
        recent = try await immich.listImmich(limit: clampedLimit * 2)
      } else {
        recent = try await photos.listPhotos()
      }
      for rec in recent where selected.count < clampedLimit {
        guard case .photo(let mediaType, _, _, _) = rec.payload,
          mediaType == .image || mediaType == .live
        else { continue }
        let encodedID = try tokenCodec.bound(to: policy, for: caller).encodeItemID(
          source: targetSource,
          rawRecordKey: rec.rawRecordKey,
          caller: caller,
          policyVersion: policy.policyVersion
        )
        selected.append((id: encodedID, keyMatch: .exact(rec.rawRecordKey), record: rec))
      }
    }

    guard !selected.isEmpty else {
      throw MCPErrorPayload.itemUnavailable()
    }

    var tileImages: [(index: Int, data: Data)] = []
    var tilesMeta: [MCPContactSheetTile] = []
    let live = targetSource == .photos ? photos as? PhotosSourceAdapter : nil
    var emitted: [NormalizedSourceRecord] = []
    for item in selected {
      try Task.checkCancellation()
      let data: Data?
      if targetSource == .immich {
        data = try? await immich.loadImmichPreviewData(matching: item.keyMatch)
      } else if let live {
        guard let checked = try? await live.checkedStill(matching: item.keyMatch),
          checked.record == item.record, !checked.data.isEmpty
        else { continue }
        emitted.append(checked.record)
        data = checked.data
      } else {
        data = try? await photos.loadLocalStillImageData(matching: item.keyMatch)
      }
      if let data, !data.isEmpty {
        let idx = tileImages.count + 1
        tileImages.append((index: idx, data: data))
        tilesMeta.append(
          MCPContactSheetTile(
            index: idx,
            id: item.id,
            when: item.record.timestamp.map(MCPDateFormatting.iso8601UTC),
            title: item.record.title,
            snippet: item.record.snippet
          )
        )
      }
    }

    try Task.checkCancellation()
    guard !tileImages.isEmpty else {
      throw MCPErrorPayload.itemUnavailable()
    }

    let composed = try PhotoPreviewSanitizer.composeContactSheet(tiles: tileImages)
    try await live?.requireCurrent(emitted)
    try await reverifyAccess(
      source: targetSource, caller: caller, expectedPolicy: policy,
      requirePreview: true)

    return MCPPhotoContactSheet(
      mimeType: "image/jpeg",
      width: composed.width,
      height: composed.height,
      bytes: composed.data.count,
      tiles: tilesMeta,
      base64Data: composed.data.base64EncodedString()
    )
  }

  private func enforcePreviewAccess(
    caller: MCPCallerKind,
    source: MCPSource = .photos
  ) async throws -> MCPPolicySnapshot {
    let policy = try await enforceSourceAccess(source: source, caller: caller)
    guard policy.isPhotoPreviewAllowed(for: caller, source: source) else {
      throw MCPErrorPayload.previewBlocked()
    }
    return policy
  }
}
