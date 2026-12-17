import Foundation
import Testing

@testable import RelayReadModel

@Suite("Apple Mail with two synced Gmail inboxes")
struct MultiAccountMailTests {
  // Both Apple Mail account UUIDs have the same prefix. The messages share a
  // sender, subject, Message-ID and timestamp, but their local bodies differ.
  private let secondAccount = "AAAAAAAA-0000-4000-8000-000000000002"

  private func prepare(_ fixture: MailReaderTests.Fixture) throws {
    try ReaderFixture.database(
      fixture.index, "DELETE FROM messages WHERE ROWID NOT IN (12345, 12346)")
    try fixture.write("Content-Type: text/plain\r\n\r\nCedar meeting notes")
    let secondFile = fixture.root.appendingPathComponent(
      "\(secondAccount)/INBOX.mbox/\(secondAccount)/Data/2/1/Messages/12346.emlx")
    try FileManager.default.createDirectory(
      at: secondFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fixture.write("Content-Type: text/plain\r\n\r\nJuniper meeting notes", to: secondFile)
  }

  @Test func bothInboxesRemainAttributableInSearchAndRead() async throws {
    let f = try await MailReaderTests.Fixture(second: secondAccount)
    defer { try? FileManager.default.removeItem(at: f.root) }
    try prepare(f)
    let resources = try await f.reader.resources()
    let labels = Dictionary(uniqueKeysWithValues: resources.map { ($0.id, $0.title) })
    #expect(Set(labels.values).count == 2)
    for label in labels.values {
      #expect(label.hasPrefix("Account ") && label.hasSuffix(" · INBOX"))
      #expect(!label.uppercased().contains("AAAAAAAA"))
    }

    let both = ReaderFixture.request(
      .mail, ids: [f.inbox, f.other], full: true, query: "Rain check")
    let results = try await f.reader.page(both)
    #expect(results.records.map(\.resourceID) == [f.other, f.inbox])
    for record in results.records {
      let resource = try #require(record.resourceID)
      let label = try #require(labels[resource])
      #expect(record.snippet.contains(label))
      guard case .mail(_, let mailbox, nil, false) = record.payload else {
        Issue.record("Search results should contain only Mail metadata")
        return
      }
      #expect(mailbox == label)
      let read = try await f.reader.read(rawRecordKey: record.rawRecordKey, request: both)
      guard case .mail(_, let origin, let body, true) = read?.payload else {
        Issue.record("Expected the selected inbox's downloaded message")
        return
      }
      #expect(origin == label)
      #expect(body == (resource == f.inbox ? "Cedar meeting notes" : "Juniper meeting notes"))
      let opposite = ReaderFixture.request(
        .mail, ids: [resource == f.inbox ? f.other : f.inbox], full: true)
      #expect(try await f.reader.read(rawRecordKey: record.rawRecordKey, request: opposite) == nil)
    }
  }

  @Test func selectionAndBodyAccessAreIndependentForEachAssistant() async throws {
    let f = try await MailReaderTests.Fixture(second: secondAccount)
    defer { try? FileManager.default.removeItem(at: f.root) }
    try prepare(f)
    let readers: [MCPSource: any MCPScopedSourceReading] = [.mail: f.reader]
    let policy = MCPPolicyStore(fileURL: f.root.appendingPathComponent("policy.json"))
    try policy.update {
      $0.local = [.mail]
      $0.localContentSources = [.mail]
    }
    let service = LiveReadModelService(
      policyStore: policy, tccChecker: LiveTCCAuthorizationChecker(scopedReaders: readers),
      fixtureBackend: InMemoryFixtureReadBackend(), scopedReaders: readers)
    func assistant(_ ids: Set<String>, full: Bool) throws -> MCPCallerKind {
      let token = UUID().uuidString
      try policy.setSelections(
        [.mail: MCPResourceSelection(resourceIDs: ids, canReadContent: full)],
        for: .local(token: token))
      return .localAssistant(id: token, catalogRevision: .expanded)
    }
    let search = try assistant([f.inbox, f.other], full: false)
    let single = try assistant([f.inbox], full: true)
    let page = try await service.searchItems(
      source: .mail, query: "Rain check", limit: 10, cursor: nil, caller: search)
    try #require(page.items.count == 2)
    #expect(Set(page.items.map(\.snippet)).count == 2)
    for item in page.items {
      #expect(!item.snippet.contains("meeting notes"))
      await #expect(throws: MCPErrorPayload.sourceDenied()) {
        try await service.readItem(source: .mail, id: item.id, caller: search)
      }
    }
    let second = try #require(page.items.first)
    let resources = try await f.reader.resources()
    let secondLabel = try #require(resources.first(where: { $0.id == f.other })?.title)
    #expect(second.snippet.contains(secondLabel))
    let visible = try await service.searchItems(
      source: .mail, query: secondLabel, limit: 10, cursor: nil, caller: search)
    #expect(visible.items.map(\.snippet) == [second.snippet])
    let hidden = try await service.searchItems(
      source: .mail, query: secondLabel, limit: 10, cursor: nil, caller: single)
    #expect(hidden.items.isEmpty && hidden.nextCursor == nil)
    await #expect(throws: MCPErrorPayload.itemUnavailable()) {
      try await service.readItem(source: .mail, id: second.id, caller: single)
    }
    let approved = try await service.listItems(
      source: .mail, limit: 10, cursor: nil, caller: single)
    #expect(approved.items.count == 1 && approved.nextCursor == nil)
    let first = try #require(approved.items.first)
    let detail = try await service.readItem(source: .mail, id: first.id, caller: single)
    guard case .mail(let mail) = detail else {
      Issue.record("Expected Mail detail")
      return
    }
    #expect(mail.mailbox != secondLabel && first.snippet.contains(mail.mailbox))
    #expect(mail.bodyAvailable && mail.bodyText == "Cedar meeting notes")
  }
}
