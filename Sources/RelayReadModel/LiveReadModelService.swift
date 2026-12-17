import Foundation

public final class LiveReadModelService: ReadModelServiceProtocol, @unchecked Sendable {
  public static let defaultLimit = 10
  public static let maxLimit = 25
  public static let maxSerializedPageBytes = 100_000
  public static let maxSerializedReadBytes = 128 * 1024

  private let policyStore: any MCPPolicyProviding
  private let tccChecker: any TCCAuthorizationChecking
  let tokenCodec: MCPTokenCodec
  private let messages: any MessagesSourceReading
  let photos: any PhotosSourceReading
  private let notes: any NotesSourceReading
  private let voiceMemos: any VoiceMemosSourceReading
  private let contacts: any ContactsSourceReading
  let immich: any ImmichSourceReading
  private let now: @Sendable () -> Date
  private let expanded: MCPScopedReads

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
    scopedReaders: [MCPSource: any MCPScopedSourceReading] = [:],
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
    self.expanded = MCPScopedReads(
      readers: scopedReaders, policy: policyStore, checker: tccChecker, codec: tokenCodec, now: now
    )
  }

  public convenience init(
    policyStore: any MCPPolicyProviding,
    tccChecker: any TCCAuthorizationChecking = StaticTCCAuthorizationChecker(),
    tokenCodec: MCPTokenCodec = MCPTokenCodec(),
    fixtureBackend: InMemoryFixtureReadBackend,
    scopedReaders: [MCPSource: any MCPScopedSourceReading] = [:],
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
      scopedReaders: fixtureBackend.scopedReaders.merging(
        scopedReaders, uniquingKeysWith: { _, rhs in rhs }),
      now: now
    )
  }

}

extension LiveReadModelService {

  public func makeReturnCheck(caller: MCPCallerKind) -> @Sendable () async throws -> Void {
    let expected = policyStore.snapshot()
    let checks = MCPReadBudget.checks
    return { [policyStore] in
      try await checks?.verify()
      let current = policyStore.freshSnapshot()
      try Task.checkCancellation()
      if let deadline = MCPReadBudget.deadline, ContinuousClock.now >= deadline {
        throw MCPErrorPayload.serviceUnavailable()
      }
      guard current.preservesAccess(of: expected, for: caller) else {
        throw MCPErrorPayload.consentChanged()
      }
    }
  }

  public func listSources(caller: MCPCallerKind) async throws -> [MCPApprovedSourceEntry] {
    let policy = policyStore.snapshot()
    let deadline = MCPReadBudget.cutoff
    let checks = MCPReadBudget.checks ?? MCPAuthorizationChecks()
    var approved: [MCPApprovedSourceEntry] = []
    for source in caller.catalogRevision.sources {
      guard policy.isAllowed(source: source, for: caller) else { continue }
      if source.isExpanded {
        guard let selection = policy.effectiveSelection(for: caller, source: source),
          expanded.readers[source] != nil,
          await tccChecker.status(for: source, selection: selection) == .authorized
        else { continue }
        checks.require(tccChecker, source: source, selection: selection)
        approved.append(
          MCPApprovedSourceEntry(
            source: source, canPreview: false, canReadContent: selection.canReadContent))
        continue
      }
      guard await tccChecker.status(for: source) == .authorized else { continue }
      checks.require(tccChecker, source: source)
      let canPreview =
        (source == .photos || source == .immich)
        && policy.isPhotoPreviewAllowed(for: caller, source: source)
      approved.append(MCPApprovedSourceEntry(source: source, canPreview: canPreview))
    }
    try await checks.verify()
    let current = policyStore.freshSnapshot()
    try Task.checkCancellation()
    guard current.preservesAccess(of: policy, for: caller) else {
      throw MCPErrorPayload.consentChanged()
    }
    if caller.catalogRevision == .expanded && ContinuousClock.now >= deadline {
      throw MCPErrorPayload.serviceUnavailable()
    }
    return approved
  }

  public func listItems(
    source: MCPSource,
    limit: Int,
    cursor: String?,
    caller: MCPCallerKind
  ) async throws -> MCPItemsPage {
    if source.isExpanded {
      return try await expanded.page(
        source: source, query: nil, limit: limit, cursor: cursor, caller: caller)
    }
    let policy = try await enforceSourceAccess(source: source, caller: caller)
    let clampedLimit = min(max(1, limit), Self.maxLimit)
    let decodedCursor = try decodeCursorIfPresent(
      cursor, source: source, query: nil, caller: caller, policy: policy)

    let snapshotTime = decodedCursor?.snapshotTime ?? now()
    let snapshotMicros =
      decodedCursor?.snapshotTimeMicros ?? MCPTokenCodec.timestampMicros(snapshotTime)
    let limitHint = decodedCursor == nil ? clampedLimit * 2 : 250

    let records = try await fetchRecords(
      source: source, query: nil, limitHint: limitHint, policy: policy, caller: caller)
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
      source: source, caller: caller, expectedPolicy: policy, requirePreview: false)
    return page
  }

  public func searchItems(
    source: MCPSource,
    query: String,
    limit: Int,
    cursor: String?,
    caller: MCPCallerKind
  ) async throws -> MCPItemsPage {
    let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedQuery.isEmpty, query.count <= 160 else {
      throw MCPErrorPayload.cursorInvalid()
    }

    if source.isExpanded {
      return try await expanded.page(
        source: source, query: query, limit: limit, cursor: cursor, caller: caller)
    }
    let policy = try await enforceSourceAccess(source: source, caller: caller)
    let clampedLimit = min(max(1, limit), Self.maxLimit)
    let decodedCursor = try decodeCursorIfPresent(
      cursor, source: source, query: query, caller: caller, policy: policy)

    let snapshotTime = decodedCursor?.snapshotTime ?? now()
    let snapshotMicros =
      decodedCursor?.snapshotTimeMicros ?? MCPTokenCodec.timestampMicros(snapshotTime)
    let limitHint = decodedCursor == nil ? clampedLimit * 2 : 250

    let records = try await fetchRecords(
      source: source, query: query, limitHint: limitHint, policy: policy, caller: caller)
    let normalizedQuery = query.precomposedStringWithCanonicalMapping
    var matched: [NormalizedSourceRecord]
    if source == .immich {
      // Immich CLIP Smart Search returns semantically matched photos even when the query words
      // do not appear literally in the filename/EXIF.
      matched = records
    } else {
      matched = records.filter { $0.matchesLiteralQuery(normalizedQuery) }
      if source == .photos, matched.isEmpty {
        let words =
          normalizedQuery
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
      source: source, caller: caller, expectedPolicy: policy, requirePreview: false)
    return page
  }

  public func readItem(
    source: MCPSource,
    id: String,
    caller: MCPCallerKind
  ) async throws -> MCPItemDetail {
    if source.isExpanded {
      return try await expanded.detail(source: source, id: id, caller: caller)
    }
    let policy = try await enforceSourceAccess(source: source, caller: caller)
    let decodedID = try decodeItemID(
      id,
      expectedSource: source,
      caller: caller,
      policy: policy
    )

    let record: NormalizedSourceRecord?
    switch source {
    case .safari, .callHistory, .whatsapp, .mail, .podcasts, .books, .folders:
      throw MCPErrorPayload.sourceDenied()
    case .messages:
      record = try await MessageProjectionHelper.withContactsAccess(
        policy: policy, caller: caller, checker: tccChecker
      ) {
        try await messages.readEligibleMessage(matching: decodedID.keyMatch)
      }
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
      source: source, caller: caller, expectedPolicy: policy, requirePreview: false)
    return detail
  }

}

extension LiveReadModelService {
  // MARK: - Internal Helpers

  func enforceSourceAccess(source: MCPSource, caller: MCPCallerKind) async throws
    -> MCPPolicySnapshot
  {
    let policy = policyStore.snapshot()
    guard policy.isAllowed(source: source, for: caller) else {
      throw MCPErrorPayload.sourceDenied()
    }
    guard await tccChecker.status(for: source) == .authorized else {
      throw MCPErrorPayload.tccRequired()
    }
    MCPReadBudget.checks?.require(tccChecker, source: source)
    return policy
  }

  func reverifyAccess(
    source: MCPSource,
    caller: MCPCallerKind,
    expectedPolicy: MCPPolicySnapshot,
    requirePreview: Bool
  ) async throws {
    guard await tccChecker.status(for: source) == .authorized else {
      throw MCPErrorPayload.tccRequired()
    }
    let latest = policyStore.freshSnapshot()
    try Task.checkCancellation()
    guard latest.preservesAccess(of: expectedPolicy, for: caller),
      latest.isAllowed(source: source, for: caller)
    else {
      throw MCPErrorPayload.consentChanged()
    }
    if requirePreview && !latest.isPhotoPreviewAllowed(for: caller, source: source) {
      throw MCPErrorPayload.consentChanged()
    }
  }

  private func decodeCursorIfPresent(
    _ cursor: String?,
    source: MCPSource,
    query: String?,
    caller: MCPCallerKind,
    policy: MCPPolicySnapshot
  ) throws -> MCPCursorPayload? {
    guard let cursor else { return nil }
    do {
      return try tokenCodec.bound(to: policy, for: caller).decodeCursor(
        cursor,
        expectedSource: source,
        expectedQuery: query,
        expectedCaller: caller,
        expectedPolicyVersion: policy.policyVersion
      )
    } catch MCPTokenError.policyVersionMismatch {
      throw MCPErrorPayload.consentChanged()
    } catch {
      throw MCPErrorPayload.cursorInvalid()
    }
  }

  func decodeItemID(
    _ id: String,
    expectedSource: MCPSource,
    caller: MCPCallerKind,
    policy: MCPPolicySnapshot
  ) throws -> MCPDecodedItemID {
    do {
      return try tokenCodec.bound(to: policy, for: caller).decodeItemID(
        id,
        expectedSource: expectedSource,
        expectedCaller: caller,
        expectedPolicyVersion: policy.policyVersion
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
    limitHint: Int, policy: MCPPolicySnapshot, caller: MCPCallerKind
  ) async throws -> [NormalizedSourceRecord] {
    switch source {
    case .safari, .callHistory, .whatsapp, .mail, .podcasts, .books, .folders:
      throw MCPErrorPayload.sourceDenied()
    case .messages:
      return try await MessageProjectionHelper.withContactsAccess(
        policy: policy, caller: caller, checker: tccChecker
      ) {
        if let query {
          return try await messages.searchEligibleMessages(query: query, limitHint: limitHint)
        }
        return try await messages.listEligibleMessages(limitHint: limitHint)
      }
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
      let scopedID = try tokenCodec.bound(to: policy, for: caller).encodeItemID(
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
      nextCursor = try tokenCodec.bound(to: policy, for: caller).encodeCursor(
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
