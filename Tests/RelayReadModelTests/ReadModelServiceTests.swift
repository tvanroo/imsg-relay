import AdditionalSourcesCore
import CryptoKit
import Foundation
import IMsgRelayCore
import Testing

@testable import RelayReadModel

private final class ServiceTestClock: @unchecked Sendable {
  private let lock = NSLock()
  private var current: Date

  init(_ date: Date) {
    self.current = date
  }

  func now() -> Date {
    lock.withLock { current }
  }

  func advance(by seconds: TimeInterval) {
    lock.withLock { current = current.addingTimeInterval(seconds) }
  }
}

@Suite("ReadModel Service Security, Filtering, Search & Pagination Tests")
struct ReadModelServiceTests {
  private func makeTempPolicyStore() throws -> (MCPPolicyStore, URL) {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("mr-service-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let store = MCPPolicyStore(fileURL: dir.appendingPathComponent("mcp-policy.json"))
    return (store, dir)
  }

  @Test(
    "OTP/2FA messages, short codes, and RelayConfig exclusions are filtered BEFORE listing/search/read"
  )
  func otpShortCodeAndConfigExclusions() async throws {
    let (policyStore, tempDir) = try makeTempPolicyStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }
    try policyStore.setLocalEnabled(.messages, enabled: true)

    let base = Date(timeIntervalSince1970: 1_765_740_000)
    let messages = [
      FixtureMessage(
        rowID: 1,
        chatID: 1,
        chatIdentifier: "+15550100101",
        chatName: "Alice",
        sender: "+15550100101",
        text: "Your verification code is 492817. Do not share this code.",
        date: base.addingTimeInterval(50)
      ),
      FixtureMessage(
        rowID: 2,
        chatID: 2,
        chatIdentifier: "88550",
        chatName: "88550",
        sender: "88550",
        text: "Reminder: package arrives tomorrow",
        date: base.addingTimeInterval(40)
      ),
      FixtureMessage(
        rowID: 3,
        chatID: 3,
        chatIdentifier: "+15550100102",
        chatName: "Blocked",
        sender: "+15550100102",
        text: "Excluded sender message",
        date: base.addingTimeInterval(30)
      ),
      FixtureMessage(
        rowID: 4,
        chatID: 4,
        chatIdentifier: "+15550100103",
        chatName: "Bob",
        sender: "+15550100103",
        text: "Secret keyword pineapple should be excluded",
        date: base.addingTimeInterval(20)
      ),
      FixtureMessage(
        rowID: 5,
        chatID: 5,
        chatIdentifier: "+15550100104",
        chatName: "Carol",
        sender: "+15550100104",
        text: "Dinner at 7pm? Check [special] price $25.50.",
        date: base.addingTimeInterval(10)
      ),
      FixtureMessage(
        rowID: 6,
        chatID: 5,
        chatIdentifier: "+15550100104",
        chatName: "Carol",
        sender: "+15550100104",
        text: "Sounds great!",
        date: base.addingTimeInterval(15),
        isFromMe: true
      ),
    ]

    // Even with excludeOTPAndShortCodes = false, OTP and short-code messages MUST still be excluded!
    let relayConfig = RelayConfig(
      excludedHandles: ["+15550100102"],
      excludedKeywords: ["pineapple"],
      excludeOTPAndShortCodes: false
    )
    let backend = InMemoryFixtureReadBackend(messages: messages, relayConfig: relayConfig)
    let service = LiveReadModelService(
      policyStore: policyStore,
      tccChecker: StaticTCCAuthorizationChecker(),
      tokenCodec: MCPTokenCodec(key: SymmetricKey(size: .bits256)),
      fixtureBackend: backend
    )

    let page = try await service.listItems(
      source: .messages, limit: 10, cursor: nil, caller: .local)
    #expect(page.items.count == 2)
    #expect(page.nextCursor == nil)
    #expect(page.items[0].snippet == "Sounds great!")
    #expect(page.items[1].snippet.contains("Dinner at 7pm?"))

    // Searching for OTP or short code text returns empty.
    let otpSearch = try await service.searchItems(
      source: .messages, query: "492817", limit: 10, cursor: nil, caller: .local
    )
    #expect(otpSearch.items.isEmpty)

    let shortCodeSearch = try await service.searchItems(
      source: .messages, query: "package", limit: 10, cursor: nil, caller: .local
    )
    #expect(shortCodeSearch.items.isEmpty)

    // Literal search with regex metacharacters works literally.
    let literalSearch = try await service.searchItems(
      source: .messages, query: "[special] price $25.50", limit: 10, cursor: nil, caller: .local
    )
    #expect(literalSearch.items.count == 1)
    let itemID = try #require(literalSearch.items.first?.id)
    let detail = try await service.readItem(source: .messages, id: itemID, caller: .local)
    guard case .messages(let msgDetail) = detail else {
      Issue.record("Expected messages detail")
      return
    }
    #expect(msgDetail.direction == .inbound)
    #expect(msgDetail.service == .iMessage)
    #expect(msgDetail.truncated == false)
  }

  @Test(
    "Descending timestamp ordering, stable tie-break, null timestamps last, and snapshot cursor pagination"
  )
  func orderingAndPagination() async throws {
    let (policyStore, tempDir) = try makeTempPolicyStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }
    try policyStore.setLocalEnabled(.voiceMemos, enabled: true)

    let t1 = Date(timeIntervalSince1970: 1_765_740_000)
    let t2 = Date(timeIntervalSince1970: 1_765_740_100)  // tie between B and C
    let memos = [
      VoiceMemoRecord(recordingID: "memo-a.m4a", title: "Alpha", recordedAt: t1, durationMs: 1000),
      VoiceMemoRecord(recordingID: "memo-b.m4a", title: "Bravo", recordedAt: t2, durationMs: 2000),
      VoiceMemoRecord(
        recordingID: "memo-c.m4a", title: "Charlie", recordedAt: t2, durationMs: 3000),
      VoiceMemoRecord(
        recordingID: "memo-nil-1.m4a", title: "Undated 1", recordedAt: nil, durationMs: 4000),
      VoiceMemoRecord(
        recordingID: "memo-nil-2.m4a", title: "Undated 2", recordedAt: nil, durationMs: 5000),
    ]

    let backend = InMemoryFixtureReadBackend(voiceMemos: memos)
    let clock = ServiceTestClock(Date(timeIntervalSince1970: 1_765_740_500))
    let codec = MCPTokenCodec(key: SymmetricKey(size: .bits256), now: { clock.now() })
    let service = LiveReadModelService(
      policyStore: policyStore,
      tccChecker: StaticTCCAuthorizationChecker(),
      tokenCodec: codec,
      fixtureBackend: backend,
      now: { clock.now() }
    )

    let full = try await service.listItems(
      source: .voiceMemos, limit: 10, cursor: nil, caller: .local)
    #expect(full.items.count == 5)
    // First two must be t2 (Bravo/Charlie), then Alpha (t1), then the two nil-timestamp items last.
    #expect(Set(full.items[0...1].map(\.title)) == ["Bravo", "Charlie"])
    #expect(full.items[2].title == "Alpha")
    #expect(full.items[3].when == nil)
    #expect(full.items[4].when == nil)

    // Paginate 2 at a time and verify exact sequence matches full list.
    let p1 = try await service.listItems(source: .voiceMemos, limit: 2, cursor: nil, caller: .local)
    #expect(p1.items.map(\.title) == full.items[0...1].map(\.title))
    let c1 = try #require(p1.nextCursor)

    let p2 = try await service.listItems(source: .voiceMemos, limit: 2, cursor: c1, caller: .local)
    #expect(p2.items.map(\.title) == full.items[2...3].map(\.title))
    let c2 = try #require(p2.nextCursor)

    let p3 = try await service.listItems(source: .voiceMemos, limit: 2, cursor: c2, caller: .local)
    #expect(p3.items.map(\.title) == [full.items[4].title])
    #expect(p3.nextCursor == nil)

    // Advancing clock beyond 300s expires cursor.
    clock.advance(by: 301)
    do {
      _ = try await service.listItems(source: .voiceMemos, limit: 2, cursor: c1, caller: .local)
      Issue.record("Expected expired cursor error")
    } catch let err as MCPErrorPayload {
      #expect(err.code == .cursorInvalid)
    }
  }

  @Test(
    "Policy revocation invalidates cursors/IDs with CONSENT_CHANGED and TCC/remote gates enforce access"
  )
  func accessControlAndRevocation() async throws {
    let (policyStore, tempDir) = try makeTempPolicyStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }
    try policyStore.setLocalSources([.notes, .contacts])
    try policyStore.setRemoteSources([.notes])

    let notes = [
      FixtureNote(
        noteID: "note-1",
        title: "Roadmap",
        folderName: "Work",
        snippet: "Q1 milestones",
        bodyText: "Q1 milestones detailed plan",
        createdAt: Date(timeIntervalSince1970: 1_765_740_000),
        modifiedAt: Date(timeIntervalSince1970: 1_765_740_010)
      ),
      FixtureNote(
        noteID: "note-2",
        title: "Groceries",
        folderName: "Home",
        snippet: "Milk",
        bodyText: "Milk and bread",
        createdAt: Date(timeIntervalSince1970: 1_765_740_000),
        modifiedAt: Date(timeIntervalSince1970: 1_765_740_005)
      ),
    ]
    let contacts = [
      AppleContactRecord(
        identifier: "contact-1",
        fullName: "Ada Lovelace",
        phones: ["+15550100199"],
        emails: ["ada@example.com"]
      )
    ]

    let tcc = StaticTCCAuthorizationChecker()
    let backend = InMemoryFixtureReadBackend(notes: notes, contacts: contacts)
    let service = LiveReadModelService(
      policyStore: policyStore,
      tccChecker: tcc,
      tokenCodec: MCPTokenCodec(key: SymmetricKey(size: .bits256)),
      fixtureBackend: backend
    )

    let remoteNotesCaller = MCPCallerKind.remote(
      grantID: "g1",
      approvedSources: [.notes, .contacts],
      previewAllowed: false
    )
    let otherRemoteCaller = MCPCallerKind.remote(
      grantID: "g2",
      approvedSources: [.notes],
      previewAllowed: false
    )

    // Remote caller sees only .notes (because .contacts is not in policy.remote).
    let remoteSources = try await service.listSources(caller: remoteNotesCaller)
    #expect(remoteSources == [MCPApprovedSourceEntry(source: .notes, canPreview: false)])

    // Local caller sees both .notes and .contacts.
    let localSources = try await service.listSources(caller: .local)
    #expect(Set(localSources.map(\MCPApprovedSourceEntry.source)) == Set([.notes, .contacts]))

    // List page 1 (limit 1) to get an item ID and cursor for remoteNotesCaller.
    let page1 = try await service.listItems(
      source: .notes, limit: 1, cursor: nil, caller: remoteNotesCaller)
    let itemID = try #require(page1.items.first?.id)
    let cursor = try #require(page1.nextCursor)

    // Caller mismatch on item read fails with ITEM_UNAVAILABLE.
    do {
      _ = try await service.readItem(source: .notes, id: itemID, caller: otherRemoteCaller)
      Issue.record("Expected caller mismatch rejection")
    } catch let err as MCPErrorPayload {
      #expect(err.code == .itemUnavailable)
    }

    // Revoking TCC fails with TCC_REQUIRED.
    tcc.setStatus(.denied, for: .notes)
    do {
      _ = try await service.readItem(source: .notes, id: itemID, caller: remoteNotesCaller)
      Issue.record("Expected TCC_REQUIRED")
    } catch let err as MCPErrorPayload {
      #expect(err.code == .tccRequired)
      #expect(err.hint == .openPermissions)
    }
    tcc.setStatus(.authorized, for: .notes)

    // Bumping policyVersion (e.g. toggling contacts) invalidates old cursors and IDs with CONSENT_CHANGED.
    try policyStore.setLocalEnabled(.contacts, enabled: false)
    do {
      _ = try await service.listItems(
        source: .notes, limit: 1, cursor: cursor, caller: remoteNotesCaller)
      Issue.record("Expected CONSENT_CHANGED for old cursor")
    } catch let err as MCPErrorPayload {
      #expect(err.code == .consentChanged)
    }

    do {
      _ = try await service.readItem(source: .notes, id: itemID, caller: remoteNotesCaller)
      Issue.record("Expected CONSENT_CHANGED for old item ID")
    } catch let err as MCPErrorPayload {
      #expect(err.code == .consentChanged)
    }

    // Disabling .notes in local cascades to remote -> SOURCE_DENIED.
    try policyStore.setLocalEnabled(.notes, enabled: false)
    do {
      _ = try await service.listItems(
        source: .notes, limit: 10, cursor: nil, caller: remoteNotesCaller)
      Issue.record("Expected SOURCE_DENIED")
    } catch let err as MCPErrorPayload {
      #expect(err.code == .sourceDenied)
    }
  }
}
