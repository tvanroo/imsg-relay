import Foundation
import IMsgRelayCore
import Testing

@testable import RelayReadModel

@Suite("Contacts enrichment follows the assistant reading Messages")
struct MCPMessageContactsTests {
  private static let handle = "+15550100101"
  private static let marker = "DirectoryOnlyJuniper"

  private struct Policy: MCPPolicyProviding {
    let value: MCPPolicySnapshot
    func snapshot() -> MCPPolicySnapshot { value }
    func freshSnapshot() -> MCPPolicySnapshot { value }
  }

  private struct Directory: ContactDirectoryProviding {
    let onResolve: @Sendable () -> Void

    func reload() {}

    func resolve(handle: String) -> ResolvedContactCard {
      onResolve()
      return ResolvedContactCard(
        fullName: MCPMessageContactsTests.marker, rawHandle: handle, normalizedHandle: handle)
    }
  }

  private static func fixture(onResolve: @escaping @Sendable () -> Void = {})
    -> InMemoryFixtureReadBackend
  {
    InMemoryFixtureReadBackend(
      messages: [
        FixtureMessage(
          rowID: 1, sender: handle, text: "Meeting tomorrow", date: Date(timeIntervalSince1970: 100)
        )
      ],
      contactsDirectory: Directory(onResolve: onResolve))
  }

  private static func check(
    _ service: LiveReadModelService, caller: MCPCallerKind, enriched: Bool
  ) async throws {
    let page = try await service.listItems(source: .messages, limit: 5, cursor: nil, caller: caller)
    let item = try #require(page.items.first)
    let expected = enriched ? marker : handle
    #expect(item.title == expected)
    let detail = try await service.readItem(source: .messages, id: item.id, caller: caller)
    guard case .messages(let message) = detail else {
      Issue.record("Expected a message")
      return
    }
    #expect(message.participant == expected)
    #expect(message.title == expected)
    let matches = try await service.searchItems(
      source: .messages, query: marker, limit: 5, cursor: nil, caller: caller)
    #expect(matches.items.count == (enriched ? 1 : 0))
  }

  @Test func concurrentIndividualAndRemoteReads() async throws {
    let allowed = MCPCallerKind.localAssistant(id: UUID().uuidString, catalogRevision: .expanded)
    let limited = MCPCallerKind.localAssistant(id: UUID().uuidString, catalogRevision: .expanded)
    let remote = MCPCallerKind.remote(
      grantID: "synthetic", approvedSources: [.messages], previewAllowed: false)
    var policy = MCPPolicySnapshot(local: [.messages, .contacts], remote: [.messages, .contacts])
    let first = try #require(allowed.identity)
    let second = try #require(limited.identity)
    policy.localAssistants = ["one": first, "two": second]
    try policy.enableIndividualLocalAccess()
    try policy.setLocalReadSources([.messages], for: second)
    let service = LiveReadModelService(
      policyStore: Policy(value: policy), fixtureBackend: Self.fixture())

    async let full: Void = Self.check(service, caller: allowed, enriched: true)
    async let restricted: Void = Self.check(service, caller: limited, enriched: false)
    async let cloud: Void = Self.check(service, caller: remote, enriched: false)
    _ = try await (full, restricted, cloud)
  }

  @Test func noLookupOutsideAuthorizedRequests() async throws {
    let backend = Self.fixture { Issue.record("Unauthorized Contacts lookup") }
    let direct = try await backend.listEligibleMessages(limitHint: 5)
    #expect(direct.first?.title == Self.handle)
    let checker = StaticTCCAuthorizationChecker()
    let policy = Policy(value: MCPPolicySnapshot(local: [.messages, .contacts]))
    checker.setStatus(.denied, for: .contacts)
    let service = LiveReadModelService(
      policyStore: policy, tccChecker: checker, fixtureBackend: backend)
    try await Self.check(service, caller: .local, enriched: false)
    let messagesOnly = LiveReadModelService(
      policyStore: Policy(value: MCPPolicySnapshot(local: [.messages])), fixtureBackend: backend)
    try await Self.check(messagesOnly, caller: .local, enriched: false)
  }

  @Test func revocationDuringLookupAndAtReturn() async throws {
    let checker = StaticTCCAuthorizationChecker()
    let policy = Policy(value: MCPPolicySnapshot(local: [.messages, .contacts]))
    let revoking = LiveReadModelService(
      policyStore: policy, tccChecker: checker,
      fixtureBackend: Self.fixture { checker.setStatus(.denied, for: .contacts) })
    await #expect(throws: MCPErrorPayload.tccRequired()) {
      try await revoking.listItems(source: .messages, limit: 5, cursor: nil, caller: .local)
    }

    checker.setStatus(.authorized, for: .contacts)
    let service = LiveReadModelService(
      policyStore: policy, tccChecker: checker, fixtureBackend: Self.fixture())
    try await MCPReadBudget.$checks.withValue(MCPAuthorizationChecks()) {
      let verify = service.makeReturnCheck(caller: .local)
      try await Self.check(service, caller: .local, enriched: true)
      checker.setStatus(.denied, for: .contacts)
      await #expect(throws: MCPErrorPayload.tccRequired()) { try await verify() }
    }
  }
}
