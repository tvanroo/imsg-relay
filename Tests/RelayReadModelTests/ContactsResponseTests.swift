import AdditionalSourcesCore
import Foundation
import IMsgRelayCore
import Testing

@testable import RelayReadModel

@Suite("Contacts response scope")
struct ContactsResponseTests {
  private final class Provider: ContactsReadProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var granted = true
    private var requests: [Set<String>?] = []
    private var canned: [AppleContactRecord] = []
    private var revokeOnRead = false

    func authorizationGranted() -> Bool { lock.withLock { granted } }
    var lookups: [Set<String>?] { lock.withLock { requests } }
    func set(_ records: [AppleContactRecord], revoke: Bool = false) {
      lock.withLock {
        canned = records
        revokeOnRead = revoke
      }
    }
    func assistantContacts(
      identifiers: Set<String>?, limit: Int, deadline: ContinuousClock.Instant
    ) throws -> [AppleContactRecord] {
      lock.withLock {
        requests.append(identifiers)
        if revokeOnRead { granted = false }
        return canned
      }
    }
  }

  private let first = AppleContactRecord(identifier: "c1", fullName: "Juniper")
  private let second = AppleContactRecord(identifier: "c2", fullName: "Camp")

  @Test func refreshOnlyTheOutgoingCards() async throws {
    let provider = Provider()
    let adapter = ContactsSourceAdapter(provider: provider)
    provider.set([first, second])
    let list = try await adapter.listContacts()
    let record = try #require(list.first(where: { $0.rawRecordKey == "c1" }))
    provider.set([first])
    try await adapter.verify([record])
    let exact = try await adapter.readContact(matching: .exact("c1"))
    #expect(record == exact)
    #expect(provider.lookups == [nil, ["c1"], ["c1"]])
    provider.set([AppleContactRecord(identifier: "c1", fullName: "Changed")])
    await #expect(throws: MCPErrorPayload.itemUnavailable()) { try await adapter.verify([record]) }
    provider.set([])
    await #expect(throws: MCPErrorPayload.itemUnavailable()) { try await adapter.verify([record]) }
  }

  @Test func missingPermissionDuringLookup() async throws {
    let provider = Provider()
    let adapter = ContactsSourceAdapter(provider: provider)
    provider.set([first], revoke: true)
    await #expect(throws: MCPErrorPayload.tccRequired()) {
      try await adapter.readContact(matching: .exact("c1"))
    }
    await #expect(throws: MCPErrorPayload.tccRequired()) { try await adapter.listContacts() }
    #expect(provider.lookups.count == 1)
  }

  @Test func ambiguousAndMismatchedIDs() async throws {
    let provider = Provider()
    let adapter = ContactsSourceAdapter(provider: provider)
    provider.set([first, first, second])
    let list = try await adapter.listContacts()
    #expect(list.map(\.rawRecordKey) == ["c2"])
    for invalid in [[first, first], [second]] {
      provider.set(invalid)
      await #expect(throws: MCPErrorPayload.itemUnavailable()) {
        try await adapter.readContact(matching: .exact("c1"))
      }
    }
    #expect(try await adapter.readContact(matching: .exact("")) == nil)
  }

  @Test func noProviderWorkAfterTimeout() async {
    let provider = Provider()
    let adapter = ContactsSourceAdapter(provider: provider)
    await #expect(throws: MCPErrorPayload.serviceUnavailable()) {
      try await MCPReadBudget.$deadline.withValue(.now) { try await adapter.listContacts() }
    }
    #expect(provider.lookups.isEmpty)
  }

  @Test func fieldsFilteredBeforeSearchAndOutput() throws {
    let card = AppleContactRecord(
      identifier: "key", fullName: "/Users/private/hidden", givenName: "Cedar",
      phones: ["+15550100222", "password: hidden", "1243"],
      emails: ["safe@example.org", "token=hidden@example.org", "secret\nhidden@example.org"])
    let record = ContactsProjectionHelper.normalize(record: card)
    #expect(record.title == "Cedar")
    #expect(!record.matchesLiteralQuery("hidden"))
    #expect(record.matchesLiteralQuery("safe@example.org"))
    guard case .contact(_, let phones, let emails) = record.payload else {
      Issue.record("Missing contact")
      return
    }
    #expect(phones == ["+15550100222"])
    #expect(emails == ["safe@example.org"])
  }

  @Test func overflowIsExplicit() {
    let card = AppleContactRecord(
      identifier: "key", fullName: "Oak",
      phones: Array(repeating: "+15550100222", count: 5) + ["+15550100777"])
    let result = ContactsProjectionHelper.normalize(record: card)
    guard case .contacts(let contact) = result.toItemDetail(id: "opaque", previewPermitted: false)
    else {
      Issue.record("Missing card")
      return
    }
    #expect(contact.phones.count == 5)
    #expect(contact.truncated)
    #expect(!result.matchesLiteralQuery("15550100777"))
  }

  @Test func messageNamesDoNotPersistAcrossReads() async throws {
    let provider = Provider()
    let resolver = CallHistoryContacts(
      authorized: { true },
      matches: { _ in
        provider.authorizationGranted() ? ["Cedar"] : ["Juniper"]
      })
    let directory = AssistantMessageDirectory(resolver: resolver)
    let policy = MCPPolicySnapshot(local: [.contacts, .messages])
    let checker = StaticTCCAuthorizationChecker()
    let handle = "+15550100222"
    #expect(directory.resolve(handle: handle).fullName == nil)
    try await AssistantMessageDirectory.withAccess(
      policy: MCPPolicySnapshot(local: [.messages]), caller: .local, checker: checker
    ) {
      #expect(directory.resolve(handle: handle).fullName == nil)
    }
    try await AssistantMessageDirectory.withAccess(policy: policy, caller: .local, checker: checker)
    {
      #expect(directory.resolve(handle: handle).fullName == "Cedar")
      provider.set([], revoke: true)
      _ = try provider.assistantContacts(identifiers: nil, limit: 1, deadline: .now)
      #expect(directory.resolve(handle: handle).fullName == "Cedar")
    }
    try await AssistantMessageDirectory.withAccess(policy: policy, caller: .local, checker: checker)
    {
      #expect(directory.resolve(handle: handle).fullName == "Juniper")
    }
  }
}
