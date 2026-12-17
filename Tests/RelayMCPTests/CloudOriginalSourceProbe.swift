import Foundation
import RelayCore
import RelayReadModel
import Testing

@testable import RelayMCP

/// Supply the one original source missing from FixtureDirectoryLoader. This
/// adapter supplies Immich. The other five are also synthetic.
struct CloudFixtureImmich: ImmichSourceReading {
  let jpeg: Data
  private let asset = NormalizedSourceRecord(
    source: .immich, rawRecordKey: "fixture-immich-asset",
    timestamp: Date(timeIntervalSince1970: 1_765_740_000),
    title: "Garden Path", snippet: "After the rain", hasPreview: true,
    searchableFields: ["Garden Path"],
    payload: .photo(mediaType: .image, width: 24, height: 32, albumNames: ["Walks"]))

  func isConfigured() async -> Bool { true }
  func listImmich(limit: Int) async throws -> [NormalizedSourceRecord] { limit > 0 ? [asset] : [] }

  func searchImmich(query: String, limit: Int) async throws -> [NormalizedSourceRecord] {
    limit > 0 && asset.title.localizedCaseInsensitiveContains(query) ? [asset] : []
  }

  func readImmich(matching keyMatch: MCPRecordKeyMatch) async throws -> NormalizedSourceRecord? {
    keyMatch.matches(asset.rawRecordKey) ? asset : nil
  }

  func loadImmichPreviewData(matching keyMatch: MCPRecordKeyMatch) async throws -> Data {
    guard keyMatch.matches(asset.rawRecordKey) else { throw MCPErrorPayload.itemUnavailable() }
    return jpeg
  }
}

/// Start at the original catalog, then exercise edits on the existing bearer
/// without changing permissions on the other connection.
struct CloudOriginalSourceProbe {
  let client: LiveCloudBridgeClient
  let deviceId: String
  let http: NoRedirectHTTPSession
  let mcpURL: URL
  let accessToken: String
  var scopedPairing = false
  private typealias IDs = [MCPSource: String]
  private let sources = Set(MCPCatalogRevision.legacy.sources)
  private let images: Set<MCPSource> = [.photos, .immich]
  private let markers = SourceProbeChecks.markers

  private func call(
    _ bearer: String, _ tool: String, _ source: MCPSource? = nil, id: String? = nil,
    query: String? = nil, denied: Bool = false
  ) async throws -> MCPJSONValue {
    var args: [String: Any] = [:]
    if let source { args["source"] = source.rawValue }
    if tool == "photos_contact_sheet" {
      args["limit"] = 1
      if let id { args["ids"] = [id] }
    } else if let id {
      args["id"] = id
    }
    if let query { args["query"] = query }
    let response = try await callRemoteMCP(
      http: http, mcpURL: mcpURL, bearer: bearer, method: "tools/call", toolName: tool,
      arguments: args, measure: scopedPairing ? nil : (bearer == accessToken ? .oauth : .direct))
    let context = "\(source?.rawValue ?? "catalog") \(tool)"
    try #require(response.status == 200, "Unexpected HTTP status for \(context)")
    if tool != "photo_preview" && tool != "photos_contact_sheet" {
      #expect(response.data.count <= 128 * 1024)
    }
    let text = String(decoding: response.data, as: UTF8.self)
    #expect(!text.contains("492817") && !text.contains("fixture-immich-asset"))
    let envelope = try MCPJSONValue.parse(text)
    let result = try #require(envelope["result"])
    let failed = result["isError"] == .bool(true)
    try #require(failed == denied, "Unexpected access result for \(context)")
    let blocks = try #require(result["content"]?.arrayValue)
    if denied {
      try SourceProbeChecks.denial(result, tool: tool)
      return result
    }
    let notice = source.flatMap { SourceNotice.text(for: $0.rawValue) }
    #expect(result["structuredContent"]?["dataNotice"]?.stringValue == notice)
    if tool == "photos_contact_sheet" || tool == "photo_preview" {
      let warnings = blocks.compactMap { $0["text"]?.stringValue }
      #expect(warnings == (notice.map { [$0] } ?? []))
    }
    if tool == "photos_contact_sheet" {
      try SourceProbeChecks.contactSheet(result, source: try #require(source), id: id)
      return result
    }
    if tool == "photo_preview" {
      try SourceProbeChecks.preview(result, source: try #require(source))
      return result
    }
    let structured = try #require(result["structuredContent"])
    let encoded = try #require(blocks.first?["text"]?.stringValue)
    #expect(try MCPJSONValue.parse(encoded) == structured)
    return structured
  }

  private func verifyReads(_ bearer: String, ids: IDs, denied: Bool) async throws {
    try #require(Set(ids.keys) == sources)
    for (source, id) in ids {
      let response = try await call(bearer, "item_read", source, id: id, denied: denied)
      if !denied {
        let item = try #require(response["item"])
        #expect(item["id"] == .string(id))
        #expect(item["source"] == .string(source.rawValue))
        let marker = try #require(markers[source])
        #expect(try item.serializedString().contains(marker.detail))
      }
      if images.contains(source) {
        _ = try await call(bearer, "photo_preview", source, id: id, denied: denied)
        _ = try await call(bearer, "photos_contact_sheet", source, id: id, denied: denied)
      }
    }
  }

  private func verifyGranted(_ bearer: String) async throws -> IDs {
    let catalog = try await call(bearer, "sources_list")
    let entries = try #require(catalog["sources"]?.arrayValue)
    let names = entries.compactMap { $0["source"]?.stringValue }
    #expect(Set(names) == Set(sources.map(\.rawValue)))
    var ids: IDs = [:]
    for (source, marker) in markers {
      let list = try await call(bearer, "items_list", source)
      let items = try #require(list["items"]?.arrayValue)
      try #require(items.count == 1)
      ids[source] = try #require(items.first?["id"]?.stringValue)
      let result = try await call(bearer, "items_search", source, query: marker.search)
      let matches = try #require(result["items"]?.arrayValue)
      try #require(matches.count == 1)
      #expect(matches.first?["source"] == .string(source.rawValue))
      #expect(try result.serializedString().contains(marker.search))
    }
    try await verifyReads(bearer, ids: ids, denied: false)
    return ids
  }

  private func edit(
    _ grant: CloudAuthorizedGrant, bearer: String, ids: IDs, other: String, otherIDs: IDs,
    keep: MCPSource
  ) async throws -> IDs {
    let off = try await client.updateGrant(
      deviceId: deviceId, grantId: grant.grantId, grantRevision: grant.grantRevision,
      catalogRevision: 2, sources: [], contentSources: [])
    let catalog = try await call(bearer, "sources_list")
    #expect(catalog["sources"]?.arrayValue?.isEmpty == true)
    for (source, marker) in markers {
      _ = try await call(bearer, "items_list", source, denied: true)
      _ = try await call(bearer, "items_search", source, query: marker.search, denied: true)
    }
    try await verifyReads(bearer, ids: ids, denied: true)
    try await verifyReads(other, ids: otherIDs, denied: false)
    // Restoring one library must not restore the other, even with a prior preview grant.
    let single = try await client.updateGrant(
      deviceId: deviceId, grantId: grant.grantId, grantRevision: off.grantRevision,
      catalogRevision: 2, sources: [keep], contentSources: [])
    let subset = try await call(bearer, "sources_list")
    let entries = try #require(subset["sources"]?.arrayValue)
    #expect(entries.map { $0["source"] } == [.string(keep.rawValue)])
    let list = try await call(bearer, "items_list", keep)
    let freshID = try #require(list["items"]?.arrayValue?.first?["id"]?.stringValue)
    _ = try await call(bearer, "item_read", keep, id: freshID)
    _ = try await call(bearer, "photo_preview", keep, id: freshID)
    _ = try await call(bearer, "photos_contact_sheet", keep)
    let excluded: MCPSource = keep == .photos ? .immich : .photos
    let priorID = try #require(ids[excluded])
    _ = try await call(bearer, "items_list", excluded, denied: true)
    _ = try await call(bearer, "photo_preview", excluded, id: priorID, denied: true)
    _ = try await call(bearer, "photos_contact_sheet", excluded, denied: true)
    let otherID: String = try #require(otherIDs[excluded])
    _ = try await call(other, "photo_preview", excluded, id: otherID)
    _ = try await client.updateGrant(
      deviceId: deviceId, grantId: grant.grantId, grantRevision: single.grantRevision,
      catalogRevision: 2, sources: sources, contentSources: [])
    try await verifyReads(bearer, ids: ids, denied: true)
    return try await verifyGranted(bearer)
  }

  func verify(clientId: String) async throws {
    try #require(sources.count == 6 && Set(markers.keys) == sources)
    if scopedPairing { return try await verifyScopedDirect(clientId: clientId) }
    let pair = try await client.issuePairingCode(deviceId: deviceId)
    let direct = pair.pairCode
    let oauthIDs = try await verifyGranted(accessToken)
    let directIDs = try await verifyGranted(direct)
    try await verifyReads(accessToken, ids: directIDs, denied: true)
    try await verifyReads(direct, ids: oauthIDs, denied: true)
    let grants = try await client.listGrants(deviceId: deviceId)
    let oauthGrant = try #require(grants.first { $0.clientId == clientId })
    let directGrant = try #require(grants.first { $0.clientId != clientId })
    let restored = try await edit(
      oauthGrant, bearer: accessToken, ids: oauthIDs, other: direct, otherIDs: directIDs,
      keep: .photos)
    _ = try await edit(
      directGrant, bearer: direct, ids: directIDs, other: accessToken, otherIDs: restored,
      keep: .immich)
    try await client.revokeGrant(deviceId: deviceId, grantId: directGrant.grantId)
    let revoked = try await callRemoteMCP(
      http: http, mcpURL: mcpURL, bearer: direct, method: "tools/call",
      toolName: "sources_list", arguments: [:])
    #expect(revoked.status == 401)
    try await verifyReads(accessToken, ids: restored, denied: false)
  }
}

extension LiveNodeIntegrationTests {
  @Test(
    "Direct prompts start empty or scoped and stay separate from browser approval",
    .enabled(
      if: LocalCloudHarness.override != nil || LocalCloudHarness.available,
      "Set MAC_RELAY_TEST_CLOUD_DIR to the platform cloud directory with npm ci installed."
    ))
  func scopedDirectRoundTrip() async throws {
    try await runRoundTrip(usePairCode: true, originalsOnly: true)
  }
}

extension CloudOriginalSourceProbe {
  private func expectSources(_ bearer: String, _ expected: Set<MCPSource>) async throws {
    let catalog = try await call(bearer, "sources_list")
    let rows = try #require(catalog["sources"]?.arrayValue)
    let names = try rows.map { row in try #require(row["source"]?.stringValue) }
    #expect(names.count == expected.count)
    #expect(Set(names) == Set(expected.map(\.rawValue)))
  }

  private func verifyScopedDirect(clientId: String) async throws {
    // The code used to approve OAuth allowed no direct reads. Only the browser's explicit
    // selection after confirmation should govern that OAuth session.
    try await expectSources(accessToken, sources)
    let before = try await client.listGrants(deviceId: deviceId)
    try #require(before.count == 1 && before[0].clientId == clientId)
    let empty = try await client.issuePairingCode(
      deviceId: deviceId, directAccess: CloudDirectAccess(sources: [], preview: false))
    try await expectSources(empty.pairCode, [])
    _ = try await call(empty.pairCode, "items_list", .messages, denied: true)
    let first = try await client.listGrants(deviceId: deviceId)
    try #require(first.count == 2)
    let direct = try #require(first.first { $0.clientId != clientId })
    #expect(direct.sources.isEmpty && !direct.allowsPhotoPreview && !direct.pendingApproval)

    let narrow = try await client.issuePairingCode(
      deviceId: deviceId, directAccess: CloudDirectAccess(sources: [.photos], preview: false))
    try await expectSources(narrow.pairCode, [.photos])
    _ = try await call(narrow.pairCode, "items_list", .notes, denied: true)
    let photos = try await call(narrow.pairCode, "items_list", .photos)
    let photoID = try #require(photos["items"]?.arrayValue?.first?["id"]?.stringValue)
    let blocked = try await callRemoteMCP(
      http: http, mcpURL: mcpURL, bearer: narrow.pairCode, method: "tools/call",
      toolName: "photo_preview", arguments: ["source": "photos", "id": photoID])
    #expect(blocked.status == 403)
    #expect(blocked.header("WWW-Authenticate")?.contains("insufficient_scope") == true)

    // A later prompt must neither revoke an established grant nor enable its sources.
    try await expectSources(empty.pairCode, [])
    let edited = try await client.updateGrant(
      deviceId: deviceId, grantId: direct.grantId, grantRevision: direct.grantRevision,
      catalogRevision: 2, sources: [.notes], contentSources: [])
    #expect(edited.sources == [.notes])
    try await expectSources(empty.pairCode, [.notes])
    let notes = try await call(empty.pairCode, "items_list", .notes)
    let noteID = try #require(notes["items"]?.arrayValue?.first?["id"]?.stringValue)
    let note = try await call(empty.pairCode, "item_read", .notes, id: noteID)
    #expect(try note.serializedString().contains("Passport, charger, adapter"))
    _ = try await call(narrow.pairCode, "item_read", .notes, id: noteID, denied: true)

    try await client.revokeGrant(deviceId: deviceId, grantId: direct.grantId)
    for tool in ["sources_list", "item_read"] {
      let response = try await callRemoteMCP(
        http: http, mcpURL: mcpURL, bearer: empty.pairCode, method: "tools/call",
        toolName: tool, arguments: tool == "item_read" ? ["source": "notes", "id": noteID] : [:])
      #expect(response.status == 401)
      #expect(response.header("WWW-Authenticate")?.contains("invalid_token") == true)
    }
    try await expectSources(narrow.pairCode, [.photos])
    try await expectSources(accessToken, sources)
    let oauthPhotos = try await call(accessToken, "items_list", .photos)
    let oauthID = try #require(oauthPhotos["items"]?.arrayValue?.first?["id"]?.stringValue)
    _ = try await call(accessToken, "photo_preview", .photos, id: oauthID)
  }
}
