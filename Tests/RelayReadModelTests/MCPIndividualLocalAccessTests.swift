import Foundation
import Testing

@testable import RelayReadModel

@Suite("Individual local assistant reads")
struct MCPIndividualLocalAccessTests {
  private let first = MCPCallerKind.localAssistant(
    id: UUID().uuidString, catalogRevision: .expanded)
  private let other = MCPCallerKind.localAssistant(
    id: UUID().uuidString, catalogRevision: .expanded)
  private let unknown = MCPCallerKind.localAssistant(
    id: UUID().uuidString, catalogRevision: .expanded)
  private let legacy = Set(MCPCatalogRevision.legacy.sources)
  private let remote = MCPCallerKind.remote(
    grantID: "test", approvedSources: [.messages, .photos, .mail], previewAllowed: true,
    deviceID: "test", contentSources: [], catalogRevision: .expanded, grantRevision: 5)

  private func makeStore() throws -> MCPPolicyStore {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = MCPPolicyStore(fileURL: url)
    let a = try #require(first.identity)
    let b = try #require(other.identity)
    try store.update { policy in
      policy.local = legacy.union([.mail])
      policy.remote = [.messages, .photos, .mail]
      policy.localAssistants = ["one": a, "two": b]
    }
    try store.setPhotoPreviewAllowed(true)
    return store
  }

  @Test func individualSettingsPersistAndLeaveRemoteApprovalsUnchanged() async throws {
    let store = try makeStore()
    defer { try? FileManager.default.removeItem(at: store.fileURL) }
    let a = try #require(first.identity)
    let remoteID = try #require(remote.identity)
    let mailbox: [MCPSource: MCPResourceSelection] = [
      .mail: MCPResourceSelection(resourceIDs: ["Inbox"], canReadContent: false)
    ]
    let prior = try store.setSelections(mailbox, for: remoteID, grantRevision: 5)
    #expect(!prior.usesIndividualLocalAccess)
    #expect(prior.localReadSources(for: nil) == legacy)
    #expect(prior.localReadSources(for: a) == legacy)
    #expect(prior.isAllowed(source: .messages, for: .local))
    let next = try store.update {
      try $0.enableIndividualLocalAccess()
      try $0.setLocalReadSources([.messages], for: a)
      try $0.setLocalSelections(mailbox, for: a)
      try $0.enableIndividualLocalAccess()
    }
    #expect(next.policyVersion == prior.policyVersion)
    #expect(next.preservesAccess(of: prior, for: remote))
    #expect(next.effectiveSelection(for: remote, source: .mail) == mailbox[.mail])
    #expect(next.isPhotoPreviewAllowed(for: remote))
    #expect(!next.isPhotoPreviewAllowed(for: first))
    #expect(next.isPhotoPreviewAllowed(for: other))
    #expect(next.isAllowed(source: .mail, for: first))
    #expect(!next.isAllowed(source: .mail, for: other))
    #expect(next.localReadSources(for: other.identity) == legacy)
    #expect(next.localReadSources(for: nil).isEmpty)
    #expect(next.localReadSources(for: a) == [.messages])
    #expect(try store.update { try $0.setLocalReadSources([.messages], for: a) } == next)
    let reader = MCPPolicyStore(fileURL: store.fileURL)
    #expect(reader.snapshot() == next)
    let service = LiveReadModelService(
      policyStore: reader, fixtureBackend: InMemoryFixtureReadBackend())
    for caller in [
      MCPCallerKind.local, unknown, .localAssistant(id: "invalid", catalogRevision: .expanded),
    ] {
      #expect(try await service.listSources(caller: caller).isEmpty)
      for source in legacy {
        await #expect(throws: MCPErrorPayload.sourceDenied()) {
          try await service.searchItems(
            source: source, query: "test", limit: 1, cursor: nil, caller: caller)
        }
      }
    }
    for source in [MCPSource.photos, .immich] {
      await #expect(throws: MCPErrorPayload.sourceDenied()) {
        try await service.previewPhoto(source: source, id: "synthetic", caller: first)
      }
      await #expect(throws: MCPErrorPayload.sourceDenied()) {
        try await service.contactSheetPhotos(source: source, ids: nil, limit: 1, caller: first)
      }
    }
  }

  @Test func newAndRemovedClientsAndCeilingChangesCannotRestoreGrants() throws {
    let store = try makeStore()
    defer { try? FileManager.default.removeItem(at: store.fileURL) }
    let a = try #require(first.identity)
    let c = try #require(unknown.identity)
    let current = try store.update {
      try $0.enableIndividualLocalAccess()
      $0.localAssistants["new"] = c
      try $0.setLocalSelections(
        [.mail: .init(resourceIDs: ["Inbox"], canReadContent: false)], for: a)
    }
    #expect(current.localReadSources(for: c).isEmpty)
    #expect(current.localReadSources(for: a) == legacy)
    try store.setLocalEnabled(.notes, enabled: false)
    let restored = try store.setLocalEnabled(.notes, enabled: true)
    #expect(restored.localReadSources(for: a) == legacy.subtracting([.notes]))
    #expect(!restored.isAllowed(source: .notes, for: other))
    try store.update { $0.localAssistants["one"] = nil }
    let reregistered = try store.update { $0.localAssistants["one"] = a }
    #expect(reregistered.localReadSources(for: a).isEmpty)
    #expect(reregistered.selections(for: a).isEmpty)
    let empty = try store.update { $0.localAssistants = [:] }
    #expect(empty.usesIndividualLocalAccess)
    #expect(store.reload() == empty)
    #expect(!empty.isAllowed(source: .messages, for: .local))
  }

  @Test func invalidGrantUpdatesRollBackBothKindsOfAccess() throws {
    let store = try makeStore()
    defer { try? FileManager.default.removeItem(at: store.fileURL) }
    let a = try #require(first.identity)
    #expect(throws: MCPErrorPayload.sourceDenied()) {
      try store.update { try $0.setLocalReadSources([.messages], for: a) }
    }
    try store.setLocalEnabled(.notes, enabled: false)
    let before = try store.update { try $0.enableIndividualLocalAccess() }
    for source in [MCPSource.notes, .mail] {
      #expect(throws: MCPErrorPayload.sourceDenied()) {
        try store.update { try $0.setLocalReadSources([source], for: a) }
      }
    }
    for caller in [unknown, remote] {
      let identity = try #require(caller.identity)
      #expect(throws: MCPErrorPayload.sourceDenied()) {
        try store.update { try $0.setLocalReadSources([.photos], for: identity) }
      }
      #expect(throws: MCPErrorPayload.sourceDenied()) {
        try store.update { try $0.setLocalSelections([:], for: identity) }
      }
    }
    #expect(throws: MCPErrorPayload.sourceDenied()) {
      try store.update {
        try $0.setLocalReadSources([], for: a)
        try $0.setLocalSelections([.mail: .init(resourceIDs: ["*"], canReadContent: false)], for: a)
      }
    }
    #expect(store.reload() == before)
  }

  @Test func oldReadersSeeNoSourcesAndMalformedPoliciesFailClosed() throws {
    let store = try makeStore()
    defer { try? FileManager.default.removeItem(at: store.fileURL) }
    let current = try store.update { try $0.enableIndividualLocalAccess() }
    let data = try JSONEncoder().encode(current)
    var raw = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let scoped = try #require(raw["scopedAccess"] as? [String: Any])
    #expect(scoped["schema"] as? Int == 3)
    #expect(raw["local"] as? [String] == [])
    #expect(raw["remote"] as? [String] == [])
    func decode(_ root: [String: Any]) throws -> MCPPolicySnapshot {
      try JSONDecoder().decode(
        MCPPolicySnapshot.self, from: JSONSerialization.data(withJSONObject: root))
    }
    raw["scopedAccess"] = nil
    let downgrade = try decode(raw)
    #expect(downgrade.local.isEmpty && downgrade.remote.isEmpty)
    let grants = try #require(scoped["individualReads"] as? [[String: Any]])
    var invalid = scoped
    invalid["individualReads"] = nil
    raw["scopedAccess"] = invalid
    #expect(throws: (any Error).self) { try decode(raw) }
    invalid = scoped
    invalid["schema"] = 2
    raw["scopedAccess"] = invalid
    #expect(throws: (any Error).self) { try decode(raw) }
    invalid = scoped
    invalid["individualReads"] = grants + grants
    raw["scopedAccess"] = invalid
    #expect(throws: (any Error).self) { try decode(raw) }
    invalid = scoped
    invalid["assistants"] = [String: Any]()
    raw["scopedAccess"] = invalid
    #expect(throws: (any Error).self) { try decode(raw) }
    raw["scopedAccess"] = scoped
    raw["local"] = ["messages"]
    #expect(throws: (any Error).self) { try decode(raw) }
  }

  @Test func revokeThenRegrantInvalidatesOnlyThatConnectionsLegacyIDs() async throws {
    let store = try makeStore()
    defer { try? FileManager.default.removeItem(at: store.fileURL) }
    let a = try #require(first.identity)
    let current = try store.update { try $0.enableIndividualLocalAccess() }
    let messages = [1, 2].map { number in
      FixtureMessage(
        rowID: Int64(number), chatID: 1, chatIdentifier: "+15550100101", chatName: "Fixture",
        sender: "+15550100101", text: "Synthetic message",
        date: Date().addingTimeInterval(-Double(number)))
    }
    let service = LiveReadModelService(
      policyStore: store, fixtureBackend: InMemoryFixtureReadBackend(messages: messages))
    let page = try await service.listItems(source: .messages, limit: 1, cursor: nil, caller: first)
    let id = try #require(page.items.first?.id)
    let cursor = try #require(page.nextCursor)
    let second = try await service.listItems(
      source: .messages, limit: 1, cursor: nil, caller: other)
    let secondID = try #require(second.items.first?.id)
    let check = service.makeReturnCheck(caller: first)
    let writer = MCPPolicyStore(fileURL: store.fileURL)
    try writer.update { try $0.setLocalReadSources([], for: a) }
    await #expect(throws: MCPErrorPayload.consentChanged()) { try await check() }
    await #expect(throws: MCPErrorPayload.sourceDenied()) {
      try await service.readItem(source: .messages, id: id, caller: first)
    }
    try writer.update { try $0.setLocalReadSources([.messages], for: a) }
    let restored = store.reload()
    #expect(restored.policyVersion == current.policyVersion)
    #expect(restored.preservesAccess(of: current, for: other))
    await #expect(throws: MCPErrorPayload.itemUnavailable()) {
      try await service.readItem(source: .messages, id: id, caller: first)
    }
    await #expect(throws: MCPErrorPayload.cursorInvalid()) {
      try await service.listItems(source: .messages, limit: 1, cursor: cursor, caller: first)
    }
    _ = try await service.readItem(source: .messages, id: secondID, caller: other)
  }
}
