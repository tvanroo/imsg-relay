import CryptoKit
import Foundation
import RelayReadModel
import Testing

@testable import RelayMCP

struct ExpandedSourceSocketTests {
  // Reuse the same two synthetic libraries as the gateway tests. Both sessions
  // here are local, and stay open as the owner changes access.
  private let sources = CloudScopeFixtures.sources

  private func search(
    _ session: LocalSourceSession, _ source: MCPSource, _ query: String
  ) async throws -> [MCPJSONValue] {
    let reply = try await session.call("items_search", source, query: query)
    return try #require(reply["structuredContent"]?["items"]?.arrayValue)
  }

  private func checkScope(
    _ session: LocalSourceSession, side: CloudScopeFixtures.Side, full: Bool
  ) async throws -> [MCPSource: String] {
    try await session.verifyCatalog(sources)
    let catalog = try await session.call("sources_list")
    let rows = try #require(catalog["structuredContent"]?["sources"]?.arrayValue)
    for row in rows { #expect(row["canReadContent"] == .bool(full)) }
    var ids: [MCPSource: String] = [:]
    for source in sources {
      let id = try await session.list(source)
      ids[source] = id
      let title = "visible-" + source.rawValue
      let metadata = try await search(session, source, title)
      try #require(metadata.count == 1)
      #expect(metadata.first?["title"] == .string(title))
      let hidden = try await search(session, source, side.other.marker(source))
      #expect(hidden.isEmpty)
      if full {
        let reply = try await session.call("item_read", source, id: id)
        let item = try #require(reply["structuredContent"]?["item"])
        #expect(item["source"] == .string(source.rawValue))
        #expect(try item.serializedString().contains(side.marker(source)))
        #expect(try !reply.serializedString().contains(side.other.markerPrefix))
      } else {
        let body = try await search(session, source, "payload")
        #expect(body.isEmpty)
        let searchID = try #require(metadata.first?["id"]?.stringValue)
        for restricted in [id, searchID] {
          _ = try await session.call("item_read", source, id: restricted, denied: true)
        }
      }
    }
    return ids
  }

  @Test func expandedSourcesStaySeparateAcrossOpenProxies() async throws {
    try #require(sources.count == 7)
    let env = try MCPTestFixtures.makeFixtureEnvironment(sources: sources, previewAllowed: false)
    defer { try? FileManager.default.removeItem(at: env.dir) }
    let fixtureDir = env.dir.appendingPathComponent("fixtures")
    let fixtures = CloudScopeFixtures()
    try fixtures.write(to: fixtureDir)
    let service = LiveReadModelService(
      policyStore: env.policyStore, tccChecker: env.tcc,
      tokenCodec: MCPTokenCodec(key: SymmetricKey(size: .bits256)),
      fixtureBackend: try FixtureDirectoryLoader.load(from: fixtureDir))
    let dir = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let socket = dir.appendingPathComponent("mcp.sock")
    let server = MCPLocalSocketServer(
      socketURL: socket, service: service, policyStore: env.policyStore)
    try #require(server.start())
    defer { server.stop() }
    let first = try LocalSourceSession(socket: socket)
    defer { first.close() }
    let second = try LocalSourceSession(socket: socket)
    defer { second.close() }
    let a = first.identity
    let b = second.identity
    let expanded = sources
    try env.policyStore.update {
      $0.localAssistants = ["first": a, "second": b]
      try $0.enableIndividualLocalAccess()
      $0.localContentSources = expanded
      $0.folderBookmarks = [
        fixtures.oauthResource: Data("one".utf8), fixtures.directResource: Data("two".utf8),
      ]
    }
    try await first.verifyCatalog([])
    try await second.verifyCatalog([])
    let full = fixtures.selections(for: .oauth, full: true)
    try env.policyStore.update {
      try $0.setLocalSelections(full, for: a)
      try $0.setLocalSelections(fixtures.selections(for: .direct, full: true), for: b)
    }
    let ids = try await checkScope(first, side: .oauth, full: true)
    let other = try await checkScope(second, side: .direct, full: true)
    try await first.rejectAction("mail_mark_read", args: ["source": "mail"])
    try await second.rejectAction("file_share", args: ["source": "folders"])
    for source in sources {
      _ = try await first.call("item_read", source, id: other[source], denied: true)
      _ = try await second.call("item_read", source, id: ids[source], denied: true)
    }
    try env.policyStore.update {
      try $0.setLocalSelections(fixtures.selections(for: .oauth, full: false), for: a)
    }
    let limited = try await checkScope(first, side: .oauth, full: false)
    for (source, id) in ids {
      _ = try await first.call("item_read", source, id: id, denied: true)
    }
    try env.policyStore.update { try $0.setLocalSelections([:], for: a) }
    try await first.verifyCatalog([])
    for source in sources {
      _ = try await first.call("items_list", source, denied: true)
      _ = try await first.call("items_search", source, query: "visible", denied: true)
    }
    _ = try await checkScope(second, side: .direct, full: true)
    try env.policyStore.update { try $0.setLocalSelections(full, for: a) }
    for source in sources {
      for stale in [ids[source], limited[source]] {
        _ = try await first.call("item_read", source, id: stale, denied: true)
      }
    }
    _ = try await checkScope(first, side: .oauth, full: true)
    first.close()
    second.close()
    #expect(await first.finished())
    #expect(await second.finished())
  }
}
