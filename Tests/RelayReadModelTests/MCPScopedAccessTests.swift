import Foundation
import Testing

@testable import RelayReadModel

@Suite("Scoped assistant access")
struct MCPScopedAccessTests {
  private let token = UUID().uuidString
  private var local: MCPCallerKind { .localAssistant(id: token, catalogRevision: .expanded) }
  private var identity: MCPAssistantIdentity { .local(token: token) }

  private func store(_ sources: Set<MCPSource> = [.mail]) throws -> MCPPolicyStore {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = MCPPolicyStore(fileURL: file)
    try store.update {
      $0.local = sources
      $0.remote = sources
      $0.localContentSources = sources.filter(\.isExpanded)
      $0.remoteContentSources = $0.localContentSources
    }
    return store
  }

  private func mail(_ id: String, mailbox: String = "A") -> FixtureScopedRecord {
    FixtureScopedRecord(
      source: .mail, key: String(repeating: "private-key-", count: 10) + id,
      resourceID: mailbox, title: "Same subject",
      payload: .mail(
        from: "Sender", mailbox: "Inbox", bodyText: "hidden-\(id)", bodyAvailable: true))
  }

  private func grant(_ name: String, content: Bool = true) -> [MCPSource: MCPResourceSelection] {
    [.mail: MCPResourceSelection(resourceIDs: [name], canReadContent: content)]
  }

  private func remote(_ revision: Int, device: String = "device", content: Bool = true)
    -> MCPCallerKind
  {
    .remote(
      grantID: "grant", approvedSources: [.mail], previewAllowed: false,
      deviceID: device, contentSources: content ? [.mail] : [], catalogRevision: .expanded,
      grantRevision: revision)
  }

  @Test("Existing catalog, old policy projection and explicit upgrade")
  func compatiblePolicy() throws {
    #expect(
      MCPCatalogRevision.legacy.sources == [
        .messages, .photos, .notes, .voiceMemos, .contacts, .immich,
      ])
    #expect(
      MCPCatalogRevision.expanded.sources.map(\.rawValue).suffix(7) == [
        "safari", "call_history", "whatsapp", "mail", "podcasts", "books", "folders",
      ])
    let store = try store([.messages, .mail])
    defer { try? FileManager.default.removeItem(at: store.fileURL) }
    let before = store.snapshot()
    #expect(!before.isAllowed(source: .mail, for: .local))
    #expect(!before.isAllowed(source: .mail, for: local))
    let approved = try store.setSelections(grant("A"), for: identity)
    #expect(approved.isAllowed(source: .mail, for: local))
    #expect(approved.policyVersion == before.policyVersion)
    #expect(try store.setSelections(grant("A"), for: identity) == approved)
    #expect(MCPPolicyStore(fileURL: store.fileURL).snapshot() == approved)
    let data = try Data(contentsOf: store.fileURL)
    #expect(!String(decoding: data, as: UTF8.self).lowercased().contains(token.lowercased()))
    var raw = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(raw["local"] as? [String] == ["messages"])
    #expect(raw["remote"] as? [String] == ["messages"])
    raw["scopedAccess"] = nil
    try JSONSerialization.data(withJSONObject: raw).write(to: store.fileURL)
    let downgraded = store.reload()
    #expect(downgraded.local == [.messages])
    #expect(downgraded.grantRevision(for: identity) == nil)
    #expect(try store.setLocalEnabled(.messages, enabled: true) == downgraded)
    raw["local"] = ["messages", "mail"]
    try JSONSerialization.data(withJSONObject: raw).write(to: store.fileURL)
    #expect(store.reload() == .empty)
  }

  @Test("Full and search-only grants are distinct, changing one does not invalidate the other")
  func disjointGrants() async throws {
    let store = try store()
    defer { try? FileManager.default.removeItem(at: store.fileURL) }
    let other = MCPAssistantIdentity.remote(deviceID: "device", grantID: "grant")
    try store.setSelections(grant("A"), for: identity)
    try store.setSelections(grant("B"), for: other, grantRevision: 2)
    let service = LiveReadModelService(
      policyStore: store,
      fixtureBackend: InMemoryFixtureReadBackend(
        scopedRecords: [mail("first"), mail("second", mailbox: "B")]))
    #expect(try await service.listSources(caller: .local).isEmpty)
    #expect(try await service.listSources(caller: remote(1)).isEmpty)
    #expect(try await service.listSources(caller: remote(2, device: "other")).isEmpty)
    let searchOnly = remote(2, content: false)
    #expect(try await service.listSources(caller: searchOnly).first?.canReadContent == false)
    let omitted = try await service.searchItems(
      source: .mail, query: "hidden-second", limit: 10,
      cursor: nil, caller: searchOnly)
    #expect(omitted.items.isEmpty && omitted.nextCursor == nil)
    let visible = try await service.searchItems(
      source: .mail, query: "Same", limit: 10, cursor: nil, caller: searchOnly)
    #expect(visible.items.count == 1 && visible.items.first?.snippet == "")
    let deniedID = try #require(visible.items.first?.id)
    await #expect(throws: MCPErrorPayload.sourceDenied()) {
      try await service.readItem(source: .mail, id: deniedID, caller: searchOnly)
    }
    let full = try await service.searchItems(
      source: .mail, query: "hidden-first", limit: 10, cursor: nil, caller: local)
    let id = try #require(full.items.first?.id)
    #expect(!id.contains("private-key"))
    await #expect(throws: MCPErrorPayload.itemUnavailable()) {
      try await service.readItem(source: .mail, id: id, caller: remote(2))
    }
    let check = service.makeReturnCheck(caller: local)
    try store.setSelections([:], for: other)
    try await check()
    let detail = try await service.readItem(source: .mail, id: id, caller: local)
    guard case .mail(let mail) = detail else {
      Issue.record("Expected Mail payload")
      return
    }
    #expect(mail.bodyText == "hidden-first")
    try store.setSelections([:], for: identity)
    try store.setSelections(grant("A"), for: identity)
    await #expect(throws: MCPErrorPayload.consentChanged()) { try await check() }
    await #expect(throws: MCPErrorPayload.itemUnavailable()) {
      try await service.readItem(source: .mail, id: id, caller: local)
    }
  }

  @Test("Bounded empty search windows continue with authenticated query and scope")
  func boundedPaging() async throws {
    let store = try store()
    defer { try? FileManager.default.removeItem(at: store.fileURL) }
    try store.setSelections(grant("A"), for: identity)
    let service = LiveReadModelService(
      policyStore: store,
      fixtureBackend: InMemoryFixtureReadBackend(
        scopedRecords: (0...300).map { mail("record-\($0)") }))
    let front = try await service.searchItems(
      source: .mail, query: "hidden-record-299", limit: 90, cursor: nil, caller: local)
    #expect(front.items.isEmpty)
    let cursor = try #require(front.nextCursor)
    await #expect(throws: MCPErrorPayload.cursorInvalid()) {
      try await service.searchItems(
        source: .mail, query: "different", limit: 10, cursor: cursor, caller: local)
    }
    let back = try await service.searchItems(
      source: .mail, query: "hidden-record-299", limit: 90, cursor: cursor, caller: local)
    #expect(back.items.count == 1 && back.nextCursor == nil)
    let page = try await service.listItems(source: .mail, limit: 999, cursor: nil, caller: local)
    #expect(page.items.count == 25)
    try store.setSelections(grant("B"), for: identity)
    await #expect(throws: MCPErrorPayload.cursorInvalid()) {
      try await service.searchItems(
        source: .mail, query: "hidden-record-299", limit: 10, cursor: cursor, caller: local)
    }
  }

  @Test("Source reductions persist through later ceiling increases and folder replacement")
  func persistRevocation() throws {
    let store = try store([.mail, .folders])
    defer { try? FileManager.default.removeItem(at: store.fileURL) }
    let root = UUID().uuidString
    try store.update { $0.folderBookmarks[root] = Data("bookmark".utf8) }
    let other = MCPAssistantIdentity.remote(deviceID: "device", grantID: "grant")
    var grants = grant("A")
    grants[.folders] = MCPResourceSelection(resourceIDs: [root])
    try store.setSelections(grants, for: identity)
    try store.setSelections(grants, for: other)
    try store.update {
      $0.folderBookmarks[root] = nil
      $0.remoteContentSources.remove(.mail)
    }
    try store.update {
      $0.folderBookmarks[root] = Data("other".utf8)
      $0.remoteContentSources.insert(.mail)
    }
    let snapshot = store.reload()
    #expect(snapshot.selections(for: identity) == grant("A"))
    #expect(snapshot.selections(for: other) == grant("A", content: false))
    #expect(throws: MCPErrorPayload.sourceDenied()) {
      try store.setSelections(grant("*"), for: identity)
    }
    try store.setLocalEnabled(.mail, enabled: false)
    try store.setLocalEnabled(.mail, enabled: true)
    #expect(store.snapshot().selections(for: identity).isEmpty)
    #expect(store.snapshot().selections(for: other).isEmpty)
  }

  @Test("Deadline and in-flight revocation discard all late results")
  func lateResults() async throws {
    let store = try store()
    defer { try? FileManager.default.removeItem(at: store.fileURL) }
    try store.setSelections(grant("A"), for: identity)
    let reader = RevokingReader(store: store, identity: identity)
    let service = LiveReadModelService(
      policyStore: store, fixtureBackend: InMemoryFixtureReadBackend(),
      scopedReaders: [.mail: reader])
    await MCPReadBudget.$deadline.withValue(.now.advanced(by: .seconds(-1))) {
      await #expect(throws: MCPErrorPayload.serviceUnavailable()) {
        try await service.listItems(source: .mail, limit: 10, cursor: nil, caller: local)
      }
    }
    await #expect(throws: MCPErrorPayload.consentChanged()) {
      try await service.listItems(source: .mail, limit: 10, cursor: nil, caller: local)
    }
  }
}

private struct RevokingReader: MCPScopedSourceReading {
  let store: MCPPolicyStore
  let identity: MCPAssistantIdentity
  func status() async -> TCCAuthorizationStatus { .authorized }
  func page(_ request: MCPScopedReadRequest) async throws -> MCPScopedPage {
    try store.setSelections([:], for: identity)
    return MCPScopedPage(records: [], nextCursor: nil, snapshot: "test")
  }
  func read(rawRecordKey: String, request: MCPScopedReadRequest) async throws
    -> NormalizedSourceRecord?
  { nil }
}

private actor DiscoveryRevocation: TCCAuthorizationChecking {
  private var revoked = false

  func status(for source: MCPSource) async -> TCCAuthorizationStatus {
    if source == .notes { revoked = true }
    return source == .messages && revoked ? .denied : .authorized
  }
}

extension MCPScopedAccessTests {
  @Test("Discovery rejects previously approved permissions lost while checking another source")
  func discoveryRevocation() async throws {
    let store = try store([.messages, .notes])
    defer { try? FileManager.default.removeItem(at: store.fileURL) }
    let service = LiveReadModelService(
      policyStore: store, tccChecker: DiscoveryRevocation(),
      fixtureBackend: InMemoryFixtureReadBackend())
    await #expect(throws: MCPErrorPayload.tccRequired()) {
      try await service.listSources(caller: .local)
    }
  }

  @Test("Final serialization guard observes TCC changes after the reader returns")
  func returnRevocation() async throws {
    let store = try store()
    defer { try? FileManager.default.removeItem(at: store.fileURL) }
    try store.setSelections(grant("A"), for: identity)
    let permissions = StaticTCCAuthorizationChecker()
    let service = LiveReadModelService(
      policyStore: store, tccChecker: permissions,
      fixtureBackend: InMemoryFixtureReadBackend(scopedRecords: [mail("first")]))
    try await MCPReadBudget.$checks.withValue(MCPAuthorizationChecks()) {
      let check = service.makeReturnCheck(caller: local)
      _ = try await service.listItems(source: .mail, limit: 1, cursor: nil, caller: local)
      permissions.setStatus(.denied, for: .mail)
      await #expect(throws: MCPErrorPayload.tccRequired()) { try await check() }
    }
  }

  @Test("Every expanded source traverses the same service for discovery, list, search and detail")
  func expandedSources() async throws {
    let expanded = Set(MCPSource.allCases.filter(\.isExpanded))
    let store = try store(expanded)
    defer { try? FileManager.default.removeItem(at: store.fileURL) }
    let root = UUID().uuidString
    try store.update { $0.folderBookmarks[root] = Data("synthetic".utf8) }
    let fixtures: [(MCPSource, String, Set<String>, NormalizedSourceRecord.Payload)] = [
      (
        .safari, "profile", ["history"],
        .safari(kind: "history", domain: "example.org", sanitizedURL: nil, lastVisitedAt: nil)
      ),
      (
        .callHistory, "phone", ["incoming"],
        .callHistory(
          service: "phone", direction: "incoming", outcome: "missed",
          durationSeconds: nil, participant: "Caller", voicemailText: "hidden-words")
      ),
      (
        .whatsapp, "group", [],
        .whatsapp(chatKind: "group", sender: "Member", direction: "incoming", text: "hello")
      ),
      (
        .mail, "inbox", [],
        .mail(from: "Example", mailbox: "Inbox", bodyText: "text", bodyAvailable: true)
      ),
      (
        .podcasts, "show", ["saved"],
        .podcasts(
          show: "Show", lastPlayedAt: nil, positionSeconds: nil, saved: true,
          queuePosition: nil, transcriptText: "hidden-words")
      ),
      (
        .books, "book", ["highlights"],
        .books(
          author: "Writer", kind: "highlight", highlight: "Quote",
          note: "hidden-words", chapter: nil)
      ),
      (.folders, root, [], .folders(format: "text", text: "Contents", pageRange: nil)),
    ]
    let rows = fixtures.map { source, resource, _, payload in
      FixtureScopedRecord(
        source: source, key: source.rawValue, resourceID: resource, title: "Title", payload: payload
      )
    }
    let selections = Dictionary(
      uniqueKeysWithValues: fixtures.map { source, resource, fields, _ in
        (
          source,
          MCPResourceSelection(resourceIDs: [resource], fields: fields, canReadContent: true)
        )
      })
    try store.setSelections(selections, for: identity)
    let service = LiveReadModelService(
      policyStore: store, fixtureBackend: InMemoryFixtureReadBackend(scopedRecords: rows))
    let discovery = try await service.listSources(caller: local)
    #expect(Set(discovery.map(\.source)) == expanded)
    #expect(discovery.allSatisfy { $0.canReadContent == true && !$0.canPreview })
    for source in expanded {
      let page = try await service.listItems(source: source, limit: 1, cursor: nil, caller: local)
      let id = try #require(page.items.first?.id)
      let missing = try await service.searchItems(
        source: source, query: "hidden-words", limit: 1, cursor: nil, caller: local)
      #expect(missing.items.isEmpty)
      let read = try await service.readItem(source: source, id: id, caller: local)
      let wire = try JSONEncoder().encode(read)
      #expect(read.source == source && read.id == id)
      #expect(try JSONDecoder().decode(MCPItemDetail.self, from: wire) == read)
      #expect(!String(decoding: wire, as: UTF8.self).contains("hidden-words"))
    }
  }
}

extension MCPScopedAccessTests {
  @Test("A stale writer cannot restore revoked access, and unprotected grants are rejected")
  func staleStore() throws {
    let store = try store()
    defer { try? FileManager.default.removeItem(at: store.fileURL) }
    try store.setSelections(grant("A"), for: identity)
    let stale = MCPPolicyStore(fileURL: store.fileURL)
    try store.setSelections([:], for: identity)
    #expect(throws: MCPErrorPayload.consentChanged()) {
      try stale.setGmailFallbackActive(true)
    }
    #expect(store.reload().selections(for: identity).isEmpty)
    try store.setSelections(grant("A"), for: identity)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o644], ofItemAtPath: store.fileURL.path)
    #expect(store.reload() == .empty)
    #expect(store.lastLoadWasCorrupt)
  }

  @Test("Opaque references bind every expanded source, device, revision, content level and query")
  func tokenBinding() throws {
    let codec = MCPTokenCodec()
    for source in MCPSource.allCases where source.isExpanded {
      let id = try codec.encodeItemID(
        source: source, rawRecordKey: UUID().uuidString,
        caller: remote(1), policyVersion: 3)
      _ = try codec.decodeItemID(
        id, expectedSource: source, expectedCaller: remote(1), expectedPolicyVersion: 3)
      for wrong in [remote(2), remote(1, device: "B"), remote(1, content: false), local] {
        #expect(throws: MCPTokenError.callerMismatch) {
          try codec.decodeItemID(
            id, expectedSource: source, expectedCaller: wrong, expectedPolicyVersion: 3)
        }
      }
    }
  }
}

extension MCPScopedAccessTests {
  @Test("Limits apply to each selected collection independently on both transports")
  func selectionLimits() throws {
    let store = try store([.mail, .books, .podcasts, .whatsapp])
    defer { try? FileManager.default.removeItem(at: store.fileURL) }
    let ids = Set((1...250).map { "id-\($0)" })
    let selections: [MCPSource: MCPResourceSelection] = [
      .books: .init(resourceIDs: ids, fields: ["library"]),
      .podcasts: .init(resourceIDs: ids, fields: ["saved"]),
      .mail: .init(resourceIDs: ids),
      .whatsapp: .init(resourceIDs: ids),
    ]
    for assistant in [identity, MCPAssistantIdentity.remote(deviceID: "mac", grantID: "grant")] {
      let accepted = try store.setSelections(selections, for: assistant)
      #expect(accepted.selections(for: assistant) == selections)
      for source in selections.keys {
        var invalid = selections
        invalid[source]?.resourceIDs.insert("extra")
        #expect(throws: MCPErrorPayload.sourceDenied()) {
          try store.setSelections(invalid, for: assistant, grantRevision: 2)
        }
        #expect(store.reload() == accepted)
      }
    }
  }

  @Test(
    "A legacy oversized grant can be reopened, narrowed, or revoked without losing other permissions"
  )
  func olderOversizedGrant() throws {
    let store = try store([.mail, .books])
    defer { try? FileManager.default.removeItem(at: store.fileURL) }
    let other = MCPAssistantIdentity.remote(deviceID: "mac", grantID: "another")
    try store.setSelections(grant("A"), for: other)
    var legacy = store.snapshot()
    let books = MCPResourceSelection(
      resourceIDs: Set((1...251).map { "book-\($0)" }), fields: ["library"])
    legacy.grants[identity] = MCPAssistantGrant(revision: 1, selections: [.books: books])
    let bytes = try JSONEncoder().encode(legacy)
    try bytes.write(to: store.fileURL, options: .atomic)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o600], ofItemAtPath: store.fileURL.path)
    #expect(store.reload() == legacy)
    var reduced = books
    reduced.resourceIDs.remove("book-1")
    try store.setSelections([.books: reduced], for: identity)
    #expect(store.reload().selections(for: identity) == [.books: reduced])
    try bytes.write(to: store.fileURL, options: .atomic)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o600], ofItemAtPath: store.fileURL.path)
    #expect(store.reload() == legacy)
    try store.setSelections([:], for: identity)
    #expect(store.reload().selections(for: identity).isEmpty)
    #expect(store.snapshot().selections(for: other) == grant("A"))
  }
}

private actor ExternalPolicyChange: TCCAuthorizationChecking {
  private var change: (@Sendable () throws -> Void)?

  func onNextCheck(_ action: @escaping @Sendable () throws -> Void) {
    change = action
  }

  func status(for source: MCPSource) async -> TCCAuthorizationStatus {
    guard let change else { return .authorized }
    self.change = nil
    do {
      try change()
      return .authorized
    } catch {
      Issue.record(error)
      return .denied
    }
  }
}

extension MCPScopedAccessTests {
  @Test("Another writer revokes access during the final check", arguments: [false, true])
  func externalReturnRevocation(remoteAccess: Bool) async throws {
    let reader = try store()
    defer { try? FileManager.default.removeItem(at: reader.fileURL) }
    let caller = remoteAccess ? remote(1) : local
    let assistant = try #require(caller.identity)
    let approved = try reader.setSelections(grant("A"), for: assistant)
    let writer = MCPPolicyStore(fileURL: reader.fileURL)
    let permissions = ExternalPolicyChange()
    let service = LiveReadModelService(
      policyStore: reader, tccChecker: permissions,
      fixtureBackend: InMemoryFixtureReadBackend(scopedRecords: [mail("first")]))
    try await MCPReadBudget.$checks.withValue(MCPAuthorizationChecks()) {
      let check = service.makeReturnCheck(caller: caller)
      let result = try await service.listItems(source: .mail, limit: 1, cursor: nil, caller: caller)
      #expect(result.items.count == 1)
      #expect(reader.reload() == approved)
      await permissions.onNextCheck { try writer.setSelections([:], for: assistant) }
      await #expect(throws: MCPErrorPayload.consentChanged()) { try await check() }
      #expect(writer.snapshot().policyVersion == approved.policyVersion)
      #expect(!writer.snapshot().isAllowed(source: .mail, for: caller))
    }
  }

  @Test("Revoke discovery and direct reads from a second store", arguments: [false, true])
  func externalSourceRevocation(discover: Bool) async throws {
    for source in [MCPSource.messages, .mail] {
      let reader = try store([source])
      defer { try? FileManager.default.removeItem(at: reader.fileURL) }
      if source == .mail { try reader.setSelections(grant("A"), for: identity) }
      let writer = MCPPolicyStore(fileURL: reader.fileURL)
      let permissions = ExternalPolicyChange()
      let service = LiveReadModelService(
        policyStore: reader, tccChecker: permissions,
        fixtureBackend: InMemoryFixtureReadBackend(scopedRecords: [mail("first")]))
      await permissions.onNextCheck { try writer.setLocalEnabled(source, enabled: false) }
      await #expect(throws: MCPErrorPayload.consentChanged()) {
        if discover {
          _ = try await service.listSources(caller: local)
        } else {
          _ = try await service.listItems(source: source, limit: 1, cursor: nil, caller: local)
        }
      }
    }
  }
}
