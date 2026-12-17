import Foundation
import RelayCore
import RelayReadModel
import Testing

@testable import RelayMCP

/// Two independent resources per source. Selecting one must not let the other
/// influence results, counts or content, even with full content access.
struct CloudScopeFixtures {
  static let sources = Set(MCPSource.allCases.filter(\.isExpanded))
  let oauthResource = UUID().uuidString
  let directResource = UUID().uuidString

  enum Side: String, CaseIterable {
    case oauth, direct

    var other: Self { self == .oauth ? .direct : .oauth }
    var markerPrefix: String { "payload-" + rawValue + "-" }
    func marker(_ source: MCPSource) -> String { markerPrefix + source.rawValue }
  }

  private func resource(for side: Side) -> String {
    side == .oauth ? oauthResource : directResource
  }

  private let filters: [MCPSource: String] = [
    .safari: "history", .callHistory: "incoming", .podcasts: "saved", .books: "library",
  ]

  func write(to directory: URL) throws {
    var rows: [FixtureScopedRecord] = []
    for source in Self.sources {
      for side in Side.allCases {
        let name = "visible-" + source.rawValue
        let marker = side.marker(source)
        let body: NormalizedSourceRecord.Payload
        switch source {
        case .safari:
          body = .safari(
            kind: "history", domain: "example.invalid",
            sanitizedURL: "https://example.invalid/" + marker, lastVisitedAt: nil)
        case .callHistory:
          body = .callHistory(
            service: "Phone", direction: "incoming", outcome: "missed",
            durationSeconds: 1, participant: "HiddenCaller", voicemailText: marker)
        case .whatsapp:
          body = .whatsapp(
            chatKind: "direct", sender: "Fixture", direction: "incoming", text: marker)
        case .mail:
          body = .mail(from: "Fixture", mailbox: "Inbox", bodyText: marker, bodyAvailable: true)
        case .podcasts:
          body = .podcasts(
            show: "Fixture", lastPlayedAt: nil, positionSeconds: 24,
            saved: true, queuePosition: 2, transcriptText: marker)
        case .books:
          body = .books(
            author: "Fixture", kind: "book", highlight: marker,
            note: "RestrictedNote", chapter: nil)
        case .folders:
          body = .folders(format: "txt", text: marker, pageRange: nil)
        default: throw CocoaError(.featureUnsupported)
        }
        rows.append(
          FixtureScopedRecord(
            source: source, key: "synthetic-key-" + marker, resourceID: resource(for: side),
            title: name,
            field: filters[source], payload: body))
      }
    }
    try JSONEncoder().encode(rows).write(to: directory.appendingPathComponent("scoped.json"))
  }

  func selections(for side: Side, full: Bool) -> [MCPSource: MCPResourceSelection] {
    var result: [MCPSource: MCPResourceSelection] = [:]
    for source in Self.sources {
      var fields = Set([filters[source]].compactMap { $0 })
      if source == .books { fields.insert("highlights") }
      if full && source == .callHistory { fields.insert("voicemail") }
      if full && source == .podcasts { fields.insert("transcripts") }
      result[source] = MCPResourceSelection(
        resourceIDs: [resource(for: side)], fields: fields, canReadContent: full)
    }
    return result
  }
}

/// Exercise one assistant through the local HTTP gateway and real Swift tunnel.
struct CloudGrantProbe {
  let client: LiveCloudBridgeClient
  let policyStore: MCPPolicyStore
  let deviceId: String
  let http: NoRedirectHTTPSession
  let mcpURL: URL
  let bearer: String
  let fixtures: CloudScopeFixtures
  let side: CloudScopeFixtures.Side
  private let expanded = CloudScopeFixtures.sources

  private func request(
    _ tool: String, _ source: MCPSource? = nil, id: String? = nil,
    query: String? = nil, expectedStatus: Int = 200
  ) async throws -> MCPJSONValue {
    var arguments: [String: Any] = [:]
    if let source { arguments["source"] = source.rawValue }
    if let id { arguments["id"] = id }
    if let query { arguments["query"] = query }
    let response = try await callRemoteMCP(
      http: http, mcpURL: mcpURL, bearer: bearer, method: "tools/call",
      toolName: tool, arguments: arguments, measure: side)
    let context = "\(side.rawValue) \(source?.rawValue ?? "catalog") \(tool)"
    try #require(response.status == expectedStatus, "Unexpected HTTP result for \(context)")
    #expect(response.data.count <= 128 * 1024)
    let text = String(decoding: response.data, as: UTF8.self)
    let forbidden = [
      side.other.markerPrefix, "synthetic-key-", fixtures.oauthResource, fixtures.directResource,
      "RestrictedNote", "HiddenCaller",
    ]
    let leaked = forbidden.contains(where: text.contains)
    #expect(!leaked, "Restricted field in \(context)")
    let envelope = try MCPJSONValue.parse(text)
    let failed = envelope["result"]?["isError"] == .bool(true)
    if failed, expectedStatus == 200 {
      try SourceProbeChecks.denial(try #require(envelope["result"]), tool: tool)
    }
    if failed || expectedStatus != 200 {
      #expect(envelope["result"]?["structuredContent"] == nil)
      #expect(!text.contains("payload-"))
    } else {
      let result = try #require(envelope["result"])
      let blocks = try #require(result["content"]?.arrayValue)
      try #require(blocks.count == 1)
      #expect(blocks.first?["type"] == .string("text"))
      let encoded = try #require(blocks.first?["text"]?.stringValue)
      let decoded = try MCPJSONValue.parse(encoded)
      let structured = try #require(result["structuredContent"])
      #expect(decoded == structured, "Inconsistent text and structured content for \(context)")
      let notice = source.flatMap { SourceNotice.text(for: $0.rawValue) }
      #expect(structured["dataNotice"]?.stringValue == notice)
    }
    return envelope
  }

  private func bind(_ grant: CloudAuthorizedGrant, full: Bool) throws {
    let assistant = MCPAssistantIdentity.remote(deviceID: deviceId, grantID: grant.grantId)
    try policyStore.setSelections(
      fixtures.selections(for: side, full: full), for: assistant, grantRevision: grant.grantRevision
    )
  }

  func approve(_ pending: CloudAuthorizedGrant) async throws -> CloudAuthorizedGrant {
    try #require(pending.sources.isDisjoint(with: expanded))
    for source in expanded {
      let denied = try await request("items_list", source, expectedStatus: 400)
      #expect(denied["error"]?["code"] == .int(-32602))
      #expect(denied["result"] == nil)
    }
    let full = try await approveTestGrant(pending, deviceId: deviceId, client: client)
    for source in expanded {
      let unbound = try await request("items_list", source)
      #expect(unbound["result"]?["isError"] == .bool(true))
    }
    try bind(full, full: true)
    return full
  }

  private func verifyCatalog(full: Bool) async throws {
    let response = try await request("sources_list")
    let entries = try #require(response["result"]?["structuredContent"]?["sources"]?.arrayValue)
    var seen = Set<MCPSource>()
    for entry in entries {
      let name = try #require(entry["source"]?.stringValue)
      let source = try #require(MCPSource(rawValue: name))
      guard expanded.contains(source) else { continue }
      #expect(entry["canReadContent"] == .bool(full))
      seen.insert(source)
    }
    #expect(seen == expanded)
  }

  private func search(_ source: MCPSource, for query: String) async throws -> [MCPJSONValue] {
    let result = try await request("items_search", source, query: query)
    #expect(try !result.serializedString().contains("payload-"))
    return try #require(result["result"]?["structuredContent"]?["items"]?.arrayValue)
  }

  func verifyFull() async throws -> [MCPSource: String] {
    try await verifyCatalog(full: true)
    var ids: [MCPSource: String] = [:]
    for source in expanded {
      let title = "visible-" + source.rawValue
      let listing = try await request("items_list", source)
      let items = try #require(listing["result"]?["structuredContent"]?["items"]?.arrayValue)
      try #require(items.count == 1)
      #expect(items.first?["title"] == .string(title))
      ids[source] = try #require(items.first?["id"]?.stringValue)
      let matches = try await search(source, for: title)
      #expect(matches.count == 1)
      #expect(matches.first?["title"] == .string(title))
      let peer = try await search(source, for: side.other.marker(source))
      #expect(peer.isEmpty)
      // Safari searches its domain and kind, never the URL path.
      let own = try await search(source, for: side.marker(source))
      #expect(own.count == (source == .safari ? 0 : 1))
    }
    try await verifyReads(ids)
    return ids
  }

  func verifyReads(_ ids: [MCPSource: String]) async throws {
    try #require(Set(ids.keys) == expanded)
    for (source, id) in ids {
      let result = try await request("item_read", source, id: id)
      let detail = try #require(result["result"]?["structuredContent"])
      #expect(try detail.serializedString().contains(side.marker(source)))
    }
  }

  func reject(_ ids: [MCPSource: String]) async throws {
    try #require(Set(ids.keys) == expanded)
    for (source, id) in ids {
      let denied = try await request("item_read", source, id: id)
      #expect(denied["result"]?["isError"] == .bool(true))
    }
  }

  func narrowAndRestore(_ full: CloudAuthorizedGrant, ids: [MCPSource: String]) async throws {
    let reduced = try await client.updateGrant(
      deviceId: deviceId, grantId: full.grantId, grantRevision: full.grantRevision,
      catalogRevision: 2, sources: full.sources, contentSources: [])
    try bind(reduced, full: false)
    try await verifyCatalog(full: false)
    try await reject(ids)
    var metadataIDs: [MCPSource: String] = [:]
    for source in expanded {
      let title = "visible-" + source.rawValue
      let metadata = try await search(source, for: title)
      try #require(metadata.count == 1)
      #expect(metadata.first?["title"] == .string(title))
      metadataIDs[source] = try #require(metadata.first?["id"]?.stringValue)
      let body = try await search(source, for: "payload")
      #expect(body.isEmpty)
    }
    try await reject(metadataIDs)
    let restored = try await client.updateGrant(
      deviceId: deviceId, grantId: reduced.grantId, grantRevision: reduced.grantRevision,
      catalogRevision: 2, sources: reduced.sources, contentSources: expanded)
    try bind(restored, full: true)
    try await reject(ids)
    try await reject(metadataIDs)
    _ = try await verifyFull()
  }
}
