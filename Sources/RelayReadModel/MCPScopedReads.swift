import Foundation

// The authenticated tokens contain only random references. The Mac keeps the private
// record keys and reader continuations in a bounded, process-local reverse index.
private final class ScopedIndex: @unchecked Sendable {
  enum Value {
    case item(key: String, resource: String)
    case page(cursor: String, snapshot: String)
  }

  private struct Entry {
    let generation: UUID
    let expires: Date
    let value: Value
  }

  private let lock = NSLock()
  private var entries: [Data: Entry] = [:]
  private var keys: [Data] = []
  private var oldest = 0

  func insert(_ value: Value, generation: UUID, now: Date, ttl: TimeInterval) -> String {
    let reference = UUID().uuidString
    let key = MCPTokenCodec.keyHash(for: reference)
    lock.withLock {
      if keys.count < 8192 {
        keys.append(key)
      } else {
        entries[keys[oldest]] = nil
        keys[oldest] = key
        oldest = (oldest + 1) % keys.count
      }
      entries[key] = Entry(
        generation: generation, expires: now.addingTimeInterval(ttl), value: value)
    }
    return reference
  }

  func get(_ key: Data, generation: UUID, now: Date) -> Value? {
    lock.withLock {
      guard let entry = entries[key], entry.generation == generation, now < entry.expires else {
        return nil
      }
      return entry.value
    }
  }
}

struct MCPScopedReads: Sendable {
  let readers: [MCPSource: any MCPScopedSourceReading]
  let policy: any MCPPolicyProviding
  let checker: any TCCAuthorizationChecking
  let codec: MCPTokenCodec
  let now: @Sendable () -> Date
  private let index = ScopedIndex()

  private struct Access {
    let reader: any MCPScopedSourceReading
    let selection: MCPResourceSelection
    let version: Int
    let generation: UUID
    let deadline: ContinuousClock.Instant
    let contacts: Bool
    let checks: MCPAuthorizationChecks
  }

  private func access(_ source: MCPSource, caller: MCPCallerKind) async throws -> Access {
    let deadline = MCPReadBudget.cutoff
    let current = policy.snapshot()
    guard let reader = readers[source],
      let generation = current.generation(for: caller),
      let selection = current.effectiveSelection(for: caller, source: source)
    else { throw MCPErrorPayload.sourceDenied() }
    try await checker.requireAccess(for: source, selection: selection)
    var contacts = false
    if [.callHistory, .whatsapp].contains(source)
      && current.isAllowed(source: .contacts, for: caller)
    {
      contacts = await checker.status(for: .contacts) == .authorized
    }
    MCPReadBudget.checks?.require(checker, source: source, selection: selection)
    if contacts { MCPReadBudget.checks?.require(checker, source: .contacts) }
    return Access(
      reader: reader, selection: selection, version: current.policyVersion,
      generation: generation, deadline: deadline, contacts: contacts,
      checks: MCPReadBudget.checks ?? MCPAuthorizationChecks())
  }

  private func recheck(_ access: Access, request: MCPScopedReadRequest, caller: MCPCallerKind)
    async throws
  {
    try request.checkDeadline()
    try await checker.requireAccess(for: request.source, selection: request.selection)
    if access.contacts, await checker.status(for: .contacts) != .authorized {
      throw MCPErrorPayload.consentChanged()
    }
    let current = policy.freshSnapshot()
    guard current.policyVersion == access.version,
      current.generation(for: caller) == access.generation,
      !access.contacts || current.isAllowed(source: .contacts, for: caller),
      current.effectiveSelection(for: caller, source: request.source) == request.selection
    else { throw MCPErrorPayload.consentChanged() }
    try await access.checks.verifyInputs()
    try request.checkDeadline()
  }

  func page(source: MCPSource, query: String?, limit: Int, cursor: String?, caller: MCPCallerKind)
    async throws -> MCPItemsPage
  {
    let access = try await access(source, caller: caller)
    let issued = now()
    var snapshotTime = issued
    var seek: String?
    var snapshot: String?
    if let cursor {
      guard
        let payload = try? codec.decodeCursor(
          cursor, expectedSource: source, expectedQuery: query,
          expectedCaller: caller, expectedPolicyVersion: access.version),
        case .page(let next, let revision) = index.get(
          payload.lastKeyHash, generation: access.generation, now: issued)
      else { throw MCPErrorPayload.cursorInvalid() }
      snapshotTime = payload.snapshotTime
      seek = next
      snapshot = revision
    }
    let request = MCPScopedReadRequest(
      source: source, selection: access.selection, contactsAllowed: access.contacts,
      query: query?.precomposedStringWithCanonicalMapping, cursor: seek, snapshot: snapshot,
      limit: limit, deadline: access.deadline)
    try request.checkDeadline()
    let page: MCPScopedPage
    do {
      page = try await MCPReadBudget.$checks.withValue(access.checks) {
        try await access.reader.page(request)
      }
    } catch let error as MCPErrorPayload {
      throw error
    } catch ReaderError.invalid where seek != nil {
      throw MCPErrorPayload.cursorInvalid()
    } catch {
      throw MCPErrorPayload.serviceUnavailable()
    }
    guard page.records.count <= request.limit, !page.snapshot.isEmpty,
      page.snapshot.utf8.count <= 4096,
      snapshot == nil || snapshot == page.snapshot
    else { throw MCPErrorPayload.cursorInvalid() }
    let items = try page.records.map { record in
      try request.checkDeadline()
      guard request.permits(record), let resource = record.resourceID,
        request.selection.resourceIDs.contains(resource),
        !record.rawRecordKey.isEmpty, record.rawRecordKey.utf8.count <= 4096
      else { throw MCPErrorPayload.itemUnavailable() }
      let reference = index.insert(
        .item(key: record.rawRecordKey, resource: resource),
        generation: access.generation, now: issued, ttl: MCPTokenCodec.itemIDTTLSeconds)
      let id = try codec.encodeItemID(
        source: source, rawRecordKey: reference,
        caller: caller, policyVersion: access.version)
      return MCPSummaryItem(
        source: source, id: id,
        when: record.timestamp.map(MCPDateFormatting.iso8601UTC),
        title: truncateUTF8OrChars(record.title, maxCharacters: 160, maxUTF8Bytes: 512).text,
        snippet: truncateUTF8OrChars(record.snippet, maxCharacters: 320, maxUTF8Bytes: 768).text,
        hasPreview: false)
    }
    var next: String?
    if let continuation = page.nextCursor {
      guard !continuation.isEmpty, continuation != seek, continuation.utf8.count <= 16384 else {
        throw MCPErrorPayload.cursorInvalid()
      }
      let key = index.insert(
        .page(cursor: continuation, snapshot: page.snapshot),
        generation: access.generation, now: issued, ttl: MCPTokenCodec.cursorTTLSeconds)
      next = try codec.encodeCursor(
        source: source, query: query, snapshotTime: snapshotTime, caller: caller,
        policyVersion: access.version, lastTimestampMicros: nil, lastKey: key)
    }
    try await recheck(access, request: request, caller: caller)
    return MCPItemsPage(items: items, nextCursor: next)
  }

  func detail(source: MCPSource, id: String, caller: MCPCallerKind) async throws -> MCPItemDetail {
    let access = try await access(source, caller: caller)
    guard access.selection.canReadContent else { throw MCPErrorPayload.sourceDenied() }
    guard
      let decoded = try? codec.decodeItemID(
        id, expectedSource: source,
        expectedCaller: caller, expectedPolicyVersion: access.version),
      case .exact(let reference) = decoded.keyMatch,
      case .item(let key, let resource) = index.get(
        MCPTokenCodec.keyHash(for: reference),
        generation: access.generation, now: now()), access.selection.resourceIDs.contains(resource)
    else { throw MCPErrorPayload.itemUnavailable() }
    let request = MCPScopedReadRequest(
      source: source, selection: access.selection,
      contactsAllowed: access.contacts, limit: 1, deadline: access.deadline)
    try request.checkDeadline()
    let record: NormalizedSourceRecord?
    do {
      record = try await MCPReadBudget.$checks.withValue(access.checks) {
        try await access.reader.read(rawRecordKey: key, request: request)
      }
    } catch ReaderError.busy {
      throw MCPErrorPayload.serviceUnavailable()
    } catch {
      throw MCPErrorPayload.itemUnavailable()
    }
    guard let record, request.permits(record), record.resourceID == resource,
      record.rawRecordKey == key
    else { throw MCPErrorPayload.itemUnavailable() }
    let detail = record.toItemDetail(id: id, previewPermitted: false)
    guard detail.source == source else { throw MCPErrorPayload.itemUnavailable() }
    try await recheck(access, request: request, caller: caller)
    return detail
  }
}

extension MCPScopedReadRequest {
  // Adapters also enforce these constraints before matching. Reject the response
  // if a reader ever returns fields outside the current selection.
  fileprivate func permits(_ record: NormalizedSourceRecord) -> Bool {
    guard record.source == source, !record.hasPreview else { return false }
    let full = selection.canReadContent
    let fields = selection.fields
    switch (source, record.payload) {
    case (.safari, .safari(let kind, _, let url, _)):
      return fields.contains(kind) && (full || url == nil)
    case (.callHistory, .callHistory(_, let direction, _, _, _, let transcript)):
      return fields.contains(direction)
        && (transcript == nil || (full && fields.contains("voicemail")))
    case (.whatsapp, .whatsapp(_, _, _, let text)):
      return full || text == nil
    case (.mail, .mail(_, _, let body, let available)):
      return (body == nil || available) && (full || !available)
    case (.podcasts, .podcasts(_, let played, let seconds, let saved, let queue, let transcript)):
      return (fields.contains("playback") || (played == nil && seconds == nil))
        && (fields.contains("saved") || saved == nil)
        && (fields.contains("queue") || queue == nil)
        && (transcript == nil || (full && fields.contains("transcripts")))
    case (.books, .books(_, let kind, let highlight, let note, _)):
      let category = ["book": "library", "note": "notes", "highlight": "highlights"]
      guard let field = category[kind], fields.contains(field) else { return false }
      return (highlight == nil || (full && fields.contains("highlights")))
        && (note == nil || (full && fields.contains("notes")))
    case (.folders, .folders(_, let text, let pageRange)):
      return full || (text == nil && pageRange == nil)
    default: return false
    }
  }
}
