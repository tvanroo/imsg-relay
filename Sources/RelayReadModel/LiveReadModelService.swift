import AdditionalSourcesCore
import Foundation
import IMsgCore
import IMsgRelayCore
import PhotosRelayCore
import RelayCore

public protocol ReadModelServiceProtocol: Sendable {
  func listSources(caller: MCPCallerKind) async throws -> [MCPApprovedSourceEntry]
  func listItems(
    source: MCPSource,
    limit: Int,
    cursor: String?,
    caller: MCPCallerKind
  ) async throws -> MCPItemsPage
  func searchItems(
    source: MCPSource,
    query: String,
    limit: Int,
    cursor: String?,
    caller: MCPCallerKind
  ) async throws -> MCPItemsPage
  func readItem(
    source: MCPSource,
    id: String,
    caller: MCPCallerKind
  ) async throws -> MCPItemDetail
  func previewPhoto(
    id: String,
    caller: MCPCallerKind
  ) async throws -> MCPPhotoPreview
  func previewPhoto(
    source: MCPSource,
    id: String,
    caller: MCPCallerKind
  ) async throws -> MCPPhotoPreview
  func contactSheetPhotos(
    source: MCPSource,
    ids: [String]?,
    limit: Int,
    caller: MCPCallerKind
  ) async throws -> MCPPhotoContactSheet
}

extension ReadModelServiceProtocol {
  public func previewPhoto(
    source: MCPSource,
    id: String,
    caller: MCPCallerKind
  ) async throws -> MCPPhotoPreview {
    try await previewPhoto(id: id, caller: caller)
  }

  public func contactSheetPhotos(
    source: MCPSource = .photos,
    ids: [String]?,
    limit: Int,
    caller: MCPCallerKind
  ) async throws -> MCPPhotoContactSheet {
    throw MCPErrorPayload.itemUnavailable()
  }
}

public final class LiveReadModelService: ReadModelServiceProtocol, @unchecked Sendable {
  public static let defaultLimit = 10
  public static let maxLimit = 25
  public static let maxSerializedPageBytes = 100_000
  public static let maxSerializedReadBytes = 128 * 1024

  private let policyStore: any MCPPolicyProviding
  private let tccChecker: any TCCAuthorizationChecking
  private let tokenCodec: MCPTokenCodec
  private let messages: any MessagesSourceReading
  private let photos: any PhotosSourceReading
  private let notes: any NotesSourceReading
  private let voiceMemos: any VoiceMemosSourceReading
  private let contacts: any ContactsSourceReading
  private let immich: any ImmichSourceReading
  private let now: @Sendable () -> Date

  public init(
    policyStore: any MCPPolicyProviding,
    tccChecker: any TCCAuthorizationChecking,
    tokenCodec: MCPTokenCodec = MCPTokenCodec(),
    messages: any MessagesSourceReading,
    photos: any PhotosSourceReading,
    notes: any NotesSourceReading,
    voiceMemos: any VoiceMemosSourceReading,
    contacts: any ContactsSourceReading,
    immich: any ImmichSourceReading = DisabledImmichSourceAdapter(),
    now: @escaping @Sendable () -> Date = Date.init
  ) {
    self.policyStore = policyStore
    self.tccChecker = tccChecker
    self.tokenCodec = tokenCodec
    self.messages = messages
    self.photos = photos
    self.notes = notes
    self.voiceMemos = voiceMemos
    self.contacts = contacts
    self.immich = immich
    self.now = now
  }

  public convenience init(
    policyStore: any MCPPolicyProviding,
    tccChecker: any TCCAuthorizationChecking = StaticTCCAuthorizationChecker(),
    tokenCodec: MCPTokenCodec = MCPTokenCodec(),
    fixtureBackend: InMemoryFixtureReadBackend,
    now: @escaping @Sendable () -> Date = Date.init
  ) {
    self.init(
      policyStore: policyStore,
      tccChecker: tccChecker,
      tokenCodec: tokenCodec,
      messages: fixtureBackend,
      photos: fixtureBackend,
      notes: fixtureBackend,
      voiceMemos: fixtureBackend,
      contacts: fixtureBackend,
      now: now
    )
  }

  // MARK: - ReadModelServiceProtocol

  public func listSources(caller: MCPCallerKind) async throws -> [MCPApprovedSourceEntry] {
    let policy = policyStore.snapshot()
    var approved: [MCPApprovedSourceEntry] = []
    for source in MCPSource.allCases {
      guard policy.isAllowed(source: source, for: caller) else { continue }
      guard await tccChecker.status(for: source) == .authorized else { continue }
      let canPreview =
        (source == .photos || source == .immich)
        && policy.isPhotoPreviewAllowed(for: caller, source: source)
      approved.append(MCPApprovedSourceEntry(source: source, canPreview: canPreview))
    }
    return approved
  }

  public func listItems(
    source: MCPSource,
    limit: Int,
    cursor: String?,
    caller: MCPCallerKind
  ) async throws -> MCPItemsPage {
    let policy = try await enforceSourceAccess(source: source, caller: caller)
    let clampedLimit = min(max(1, limit), Self.maxLimit)
    let decodedCursor = try decodeCursorIfPresent(
      cursor,
      source: source,
      query: nil,
      caller: caller,
      policyVersion: policy.policyVersion
    )

    let snapshotTime = decodedCursor?.snapshotTime ?? now()
    let snapshotMicros =
      decodedCursor?.snapshotTimeMicros ?? MCPTokenCodec.timestampMicros(snapshotTime)
    let limitHint = decodedCursor == nil ? clampedLimit * 2 : 250

    let records = try await fetchRecords(source: source, query: nil, limitHint: limitHint)
    let page = try buildPage(
      from: records,
      source: source,
      query: nil,
      limit: clampedLimit,
      snapshotTime: snapshotTime,
      snapshotMicros: snapshotMicros,
      cursor: decodedCursor,
      caller: caller,
      policy: policy
    )

    try await reverifyAccess(
      source: source, caller: caller, expectedVersion: policy.policyVersion, requirePreview: false)
    return page
  }

  public func searchItems(
    source: MCPSource,
    query: String,
    limit: Int,
    cursor: String?,
    caller: MCPCallerKind
  ) async throws -> MCPItemsPage {
    let policy = try await enforceSourceAccess(source: source, caller: caller)
    let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedQuery.isEmpty, query.count <= 160 else {
      throw MCPErrorPayload.cursorInvalid()
    }

    let clampedLimit = min(max(1, limit), Self.maxLimit)
    let decodedCursor = try decodeCursorIfPresent(
      cursor,
      source: source,
      query: query,
      caller: caller,
      policyVersion: policy.policyVersion
    )

    let snapshotTime = decodedCursor?.snapshotTime ?? now()
    let snapshotMicros =
      decodedCursor?.snapshotTimeMicros ?? MCPTokenCodec.timestampMicros(snapshotTime)
    let limitHint = decodedCursor == nil ? clampedLimit * 2 : 250

    let records = try await fetchRecords(source: source, query: query, limitHint: limitHint)
    let normalizedQuery = query.precomposedStringWithCanonicalMapping
    var matched: [NormalizedSourceRecord]
    if source == .immich {
      // Immich CLIP Smart Search returns semantically matched photos even when the query words
      // do not appear literally in the filename/EXIF.
      matched = records
    } else {
      matched = records.filter { $0.matchesLiteralQuery(normalizedQuery) }
      if source == .photos, matched.isEmpty {
        let words = normalizedQuery
          .lowercased()
          .split(whereSeparator: { $0.isWhitespace })
          .map(String.init)
          .filter { $0.count >= 2 }
        if words.count > 1 {
          matched = records.filter { record in
            let haystack = record.searchableFields.joined(separator: " ").lowercased()
            return words.allSatisfy { haystack.contains($0) }
          }
        }
      }
    }

    let page = try buildPage(
      from: matched,
      source: source,
      query: query,
      limit: clampedLimit,
      snapshotTime: snapshotTime,
      snapshotMicros: snapshotMicros,
      cursor: decodedCursor,
      caller: caller,
      policy: policy
    )

    try await reverifyAccess(
      source: source, caller: caller, expectedVersion: policy.policyVersion, requirePreview: false)
    return page
  }

  public func readItem(
    source: MCPSource,
    id: String,
    caller: MCPCallerKind
  ) async throws -> MCPItemDetail {
    let policy = try await enforceSourceAccess(source: source, caller: caller)
    let decodedID = try decodeItemID(
      id,
      expectedSource: source,
      caller: caller,
      policyVersion: policy.policyVersion
    )

    let record: NormalizedSourceRecord?
    switch source {
    case .messages:
      record = try await messages.readEligibleMessage(matching: decodedID.keyMatch)
    case .photos:
      record = try await photos.readPhoto(matching: decodedID.keyMatch)
    case .notes:
      record = try await notes.readNote(matching: decodedID.keyMatch)
    case .voiceMemos:
      record = try await voiceMemos.readVoiceMemo(matching: decodedID.keyMatch)
    case .contacts:
      record = try await contacts.readContact(matching: decodedID.keyMatch)
    case .immich:
      record = try await immich.readImmich(matching: decodedID.keyMatch)
    }

    guard let record else {
      throw MCPErrorPayload.itemUnavailable()
    }

    let detail = record.toItemDetail(
      id: id,
      previewPermitted: policy.isPhotoPreviewAllowed(
        for: caller,
        source: source == .immich ? .immich : .photos
      )
    )
    let encodedSize = (try? JSONEncoder().encode(MCPItemReadResponse(item: detail)).count) ?? 0
    if encodedSize > Self.maxSerializedReadBytes {
      throw MCPErrorPayload.resultTooLarge()
    }

    try await reverifyAccess(
      source: source, caller: caller, expectedVersion: policy.policyVersion, requirePreview: false)
    return detail
  }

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
    let targetSource: MCPSource = (source == .immich) ? .immich : .photos
    let policy = try await enforcePreviewAccess(caller: caller, source: targetSource)
    let decodedID = try decodeItemID(
      id,
      expectedSource: targetSource,
      caller: caller,
      policyVersion: policy.policyVersion
    )

    let rawImageData: Data
    if targetSource == .immich {
      rawImageData = try await immich.loadImmichPreviewData(matching: decodedID.keyMatch)
    } else {
      rawImageData = try await photos.loadLocalStillImageData(matching: decodedID.keyMatch)
    }
    let sanitized = try PhotoPreviewSanitizer.sanitizeStillImage(data: rawImageData)

    try await reverifyAccess(
      source: targetSource, caller: caller, expectedVersion: policy.policyVersion,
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
    let targetSource: MCPSource = (source == .immich) ? .immich : .photos
    let policy = try await enforcePreviewAccess(caller: caller, source: targetSource)
    let clampedLimit = max(1, min(limit, 9))

    var selected: [(id: String, keyMatch: MCPRecordKeyMatch, record: NormalizedSourceRecord)] = []
    if let ids, !ids.isEmpty {
      for rawID in ids.prefix(9) {
        let decoded = try decodeItemID(
          rawID,
          expectedSource: targetSource,
          caller: caller,
          policyVersion: policy.policyVersion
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
        let encodedID = try tokenCodec.encodeItemID(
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
    for item in selected {
      let data: Data?
      if targetSource == .immich {
        data = try? await immich.loadImmichPreviewData(matching: item.keyMatch)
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

    guard !tileImages.isEmpty else {
      throw MCPErrorPayload.itemUnavailable()
    }

    let composed = try PhotoPreviewSanitizer.composeContactSheet(tiles: tileImages)
    try await reverifyAccess(
      source: targetSource, caller: caller, expectedVersion: policy.policyVersion,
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
}

extension LiveReadModelService {
  // MARK: - Internal Helpers

  private func enforceSourceAccess(source: MCPSource, caller: MCPCallerKind) async throws
    -> MCPPolicySnapshot
  {
    let policy = policyStore.snapshot()
    guard policy.isAllowed(source: source, for: caller) else {
      throw MCPErrorPayload.sourceDenied()
    }
    guard await tccChecker.status(for: source) == .authorized else {
      throw MCPErrorPayload.tccRequired()
    }
    return policy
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

  private func reverifyAccess(
    source: MCPSource,
    caller: MCPCallerKind,
    expectedVersion: Int,
    requirePreview: Bool
  ) async throws {
    let latest = policyStore.snapshot()
    guard latest.policyVersion == expectedVersion,
      latest.isAllowed(source: source, for: caller)
    else {
      throw MCPErrorPayload.consentChanged()
    }
    if requirePreview && !latest.isPhotoPreviewAllowed(for: caller, source: source) {
      throw MCPErrorPayload.consentChanged()
    }
    guard await tccChecker.status(for: source) == .authorized else {
      throw MCPErrorPayload.tccRequired()
    }
  }

  private func decodeCursorIfPresent(
    _ cursor: String?,
    source: MCPSource,
    query: String?,
    caller: MCPCallerKind,
    policyVersion: Int
  ) throws -> MCPCursorPayload? {
    guard let cursor else { return nil }
    do {
      return try tokenCodec.decodeCursor(
        cursor,
        expectedSource: source,
        expectedQuery: query,
        expectedCaller: caller,
        expectedPolicyVersion: policyVersion
      )
    } catch MCPTokenError.policyVersionMismatch {
      throw MCPErrorPayload.consentChanged()
    } catch {
      throw MCPErrorPayload.cursorInvalid()
    }
  }

  private func decodeItemID(
    _ id: String,
    expectedSource: MCPSource,
    caller: MCPCallerKind,
    policyVersion: Int
  ) throws -> MCPDecodedItemID {
    do {
      return try tokenCodec.decodeItemID(
        id,
        expectedSource: expectedSource,
        expectedCaller: caller,
        expectedPolicyVersion: policyVersion
      )
    } catch MCPTokenError.policyVersionMismatch {
      throw MCPErrorPayload.consentChanged()
    } catch {
      throw MCPErrorPayload.itemUnavailable()
    }
  }

  private func fetchRecords(
    source: MCPSource,
    query: String?,
    limitHint: Int
  ) async throws -> [NormalizedSourceRecord] {
    switch source {
    case .messages:
      if let query {
        return try await messages.searchEligibleMessages(query: query, limitHint: limitHint)
      }
      return try await messages.listEligibleMessages(limitHint: limitHint)
    case .photos:
      if let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return try await photos.searchPhotos(query: query)
      }
      return try await photos.listPhotos()
    case .notes:
      return try await notes.listNotes()
    case .voiceMemos:
      return try await voiceMemos.listVoiceMemos()
    case .contacts:
      return try await contacts.listContacts()
    case .immich:
      if let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return try await immich.searchImmich(query: query, limit: limitHint)
      }
      return try await immich.listImmich(limit: limitHint)
    }
  }

  private func buildPage(
    from records: [NormalizedSourceRecord],
    source: MCPSource,
    query: String?,
    limit: Int,
    snapshotTime: Date,
    snapshotMicros: Int64,
    cursor: MCPCursorPayload?,
    caller: MCPCallerKind,
    policy: MCPPolicySnapshot
  ) throws -> MCPItemsPage {
    let previewPermitted = policy.isPhotoPreviewAllowed(for: caller, source: source)
    let sorted =
      records
      .filter { $0.timestampMicros.map { $0 <= snapshotMicros } ?? true }
      .sorted(by: NormalizedSourceRecord.newestFirstOrder)

    let remaining: [NormalizedSourceRecord]
    if let cursor {
      remaining = sorted.filter { record in
        isAfterCursor(record: record, cursor: cursor)
      }
    } else {
      remaining = sorted
    }

    let encoder = JSONEncoder()
    var pageItems: [MCPSummaryItem] = []
    var pageRecords: [NormalizedSourceRecord] = []
    var runningBytes = 32  // envelope overhead

    for record in remaining.prefix(limit) {
      let scopedID = try tokenCodec.encodeItemID(
        source: source,
        rawRecordKey: record.rawRecordKey,
        caller: caller,
        policyVersion: policy.policyVersion
      )
      let summary = record.toSummaryItem(id: scopedID, previewPermitted: previewPermitted)
      let itemBytes = (try? encoder.encode(summary).count) ?? 512
      if !pageItems.isEmpty && runningBytes + itemBytes > Self.maxSerializedPageBytes {
        break
      }
      if pageItems.isEmpty && itemBytes > Self.maxSerializedReadBytes {
        throw MCPErrorPayload.resultTooLarge()
      }
      runningBytes += itemBytes + 2
      pageItems.append(summary)
      pageRecords.append(record)
    }

    let hasMore = remaining.count > pageItems.count
    let nextCursor: String?
    if hasMore, let lastRecord = pageRecords.last {
      nextCursor = try tokenCodec.encodeCursor(
        source: source,
        query: query,
        snapshotTime: snapshotTime,
        caller: caller,
        policyVersion: policy.policyVersion,
        lastTimestampMicros: lastRecord.timestampMicros,
        lastKey: lastRecord.rawRecordKey
      )
    } else {
      nextCursor = nil
    }

    return MCPItemsPage(items: pageItems, nextCursor: nextCursor)
  }

  private func isAfterCursor(record: NormalizedSourceRecord, cursor: MCPCursorPayload) -> Bool {
    switch (record.timestampMicros, cursor.lastTimestampMicros) {
    case (.some(let rts), .some(let cts)):
      if rts != cts { return rts < cts }
      return cursor.lastKeyHash.lexicographicallyPrecedes(record.stableKeyHash)
    case (.none, .some):
      return true
    case (.some, .none):
      return false
    case (.none, .none):
      return cursor.lastKeyHash.lexicographicallyPrecedes(record.stableKeyHash)
    }
  }
}
