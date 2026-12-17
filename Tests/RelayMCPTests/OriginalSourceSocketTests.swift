import CryptoKit
import Darwin
import Foundation
import RelayReadModel
import Testing

@testable import RelayMCP

/// Keep proxy sessions open while permissions change in the shared policy store.
struct LocalSourceSession {
  let identity: MCPAssistantIdentity
  private let input = Pipe()
  private let output = Pipe()
  private let proxy: Task<Bool, Never>

  init(socket: URL) throws {
    let token = UUID().uuidString
    identity = .local(token: token)
    guard let credential = MCPLocalAssistantCredential(token: token) else {
      throw CocoaError(.fileReadCorruptFile)
    }
    let reader = input.fileHandleForReading
    let writer = output.fileHandleForWriting
    let fd = output.fileHandleForReading.fileDescriptor
    try #require(fcntl(fd, F_SETFL, O_NONBLOCK) == 0)
    proxy = Task {
      await MCPLocalSocketClientProxy.tryRunProxy(
        socketURL: socket, credential: credential, inputHandle: reader, outputHandle: writer)
    }
  }

  func close() { try? input.fileHandleForWriting.close() }
  func finished() async -> Bool { await proxy.value }

  func call(
    _ tool: String, _ source: MCPSource? = nil, id: String? = nil, query: String? = nil,
    denied: Bool = false
  ) async throws -> MCPJSONValue {
    var args: [String: Any] = [:]
    if let source { args["source"] = source.rawValue }
    if tool == "photos_contact_sheet" {
      args["limit"] = 1
      if let id { args["ids"] = [id] }
    } else if let id {
      args["id"] = id
    }
    if let query {
      args["query"] = query
    } else if tool == "items_search", let source {
      let marker = try #require(SourceProbeChecks.markers[source])
      args["query"] = marker.search
    }
    let envelope = try await exchange(tool, args)
    let response = try #require(envelope["result"])
    let failed = response["isError"] == .bool(true)
    try #require(
      failed == denied, "Unexpected permission for \(source?.rawValue ?? "catalog") \(tool)")
    if denied || (source?.isExpanded == true && tool != "item_read") {
      #expect(try !response.serializedString().contains("payload-"))
    }
    if denied {
      try SourceProbeChecks.denial(response, tool: tool)
    }
    return response
  }

  func rejectAction(_ tool: String, args: [String: String]) async throws {
    let envelope = try await exchange(tool, args)
    #expect(envelope["error"]?["code"] == .int(-32602))
    #expect(envelope["result"] == nil)
  }

  /// Exactly one small request outstanding. Never wait for EOF or block a Swift
  /// executor waiting for pipe capacity. A missing reply fails within five seconds.
  private func exchange(_ tool: String, _ args: [String: Any]) async throws -> MCPJSONValue {
    let frame = try JSONSerialization.data(
      withJSONObject: [
        "jsonrpc": "2.0", "method": "tools/call", "id": 1,
        "params": ["name": tool, "arguments": args] as [String: Any],
      ] as [String: Any])
    try #require(frame.count < 4096)
    try input.fileHandleForWriting.write(contentsOf: frame + Data([10]))
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    var bytes = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while bytes.last != 10 {
      try Task.checkCancellation()
      guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
      let count = Darwin.read(output.fileHandleForReading.fileDescriptor, &buffer, buffer.count)
      if count > 0 {
        bytes.append(contentsOf: buffer.prefix(count))
        try #require(bytes.count <= 128 * 1024)
      } else if count < 0 && (errno == EAGAIN || errno == EINTR) {
        try await Task.sleep(for: .milliseconds(1))
      } else {
        throw CocoaError(.fileReadUnknown)
      }
    }
    let text = String(decoding: bytes, as: UTF8.self)
    #expect(!text.contains("492817") && !text.contains("fixture-immich-asset"))
    return try MCPJSONValue.parse(text)
  }

  func verifyCatalog(_ sources: Set<MCPSource>, previews: Set<MCPSource> = []) async throws {
    let response = try await call("sources_list")
    let entries = try #require(response["structuredContent"]?["sources"]?.arrayValue)
    #expect(Set(entries.compactMap { $0["source"]?.stringValue }) == Set(sources.map(\.rawValue)))
    let images = entries.filter { $0["canPreview"] == .bool(true) }
    #expect(Set(images.compactMap { $0["source"]?.stringValue }) == Set(previews.map(\.rawValue)))
  }

  func verifyRead(_ source: MCPSource, id: String, preview: Bool) async throws {
    let response = try await call("item_read", source, id: id)
    let item = try #require(response["structuredContent"]?["item"])
    #expect(item["source"] == .string(source.rawValue))
    #expect(item["id"] == .string(id))
    let marker = try #require(SourceProbeChecks.markers[source])
    #expect(try item.serializedString().contains(marker.detail))
    let matches = try await call("items_search", source)
    let rows = try #require(matches["structuredContent"]?["items"]?.arrayValue)
    try #require(rows.count == 1)
    #expect(try rows[0].serializedString().contains(marker.search))
    if source == .photos || source == .immich {
      #expect(item["hasPreview"] == .bool(preview))
      let image = try await call("photo_preview", source, id: id, denied: !preview)
      if preview {
        try SourceProbeChecks.preview(image, source: source)
      }
      try await verifySheets(source, id: id, denied: !preview)
    }
  }

  // An omitted ID asks for recent photos and must obey the same preview grant.
  func verifySheets(_ source: MCPSource, id: String, denied: Bool) async throws {
    for requested in [id, nil] {
      let sheet = try await call("photos_contact_sheet", source, id: requested, denied: denied)
      if !denied {
        try SourceProbeChecks.contactSheet(sheet, source: source, id: requested)
      }
    }
  }

  func list(_ source: MCPSource) async throws -> String {
    let response = try await call("items_list", source)
    let items = try #require(response["structuredContent"]?["items"]?.arrayValue)
    try #require(items.count == 1)
    return try #require(items.first?["id"]?.stringValue)
  }
}

struct OriginalSourceSocketTests {
  @Test func originalSourcesStaySeparateAcrossOpenProxies() async throws {
    let env = try MCPTestFixtures.makeFixtureEnvironment(
      sources: Set(MCPCatalogRevision.legacy.sources))
    defer { try? FileManager.default.removeItem(at: env.dir) }
    let backend = try FixtureDirectoryLoader.load(from: env.dir.appendingPathComponent("fixtures"))
    let service = LiveReadModelService(
      policyStore: env.policyStore, tccChecker: env.tcc,
      tokenCodec: MCPTokenCodec(key: SymmetricKey(size: .bits256)),
      messages: backend, photos: backend, notes: backend, voiceMemos: backend, contacts: backend,
      immich: CloudFixtureImmich(
        jpeg: try MCPTestFixtures.makeSyntheticJPEGData(width: 24, height: 32, warm: true)))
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
    let unknown = try LocalSourceSession(socket: socket)
    defer { unknown.close() }
    let a: Set<MCPSource> = [.messages, .photos, .notes]
    let b: Set<MCPSource> = [.contacts, .immich, .voiceMemos]
    let firstID = first.identity
    let secondID = second.identity
    try env.policyStore.update {
      $0.localAssistants = ["first": firstID, "second": secondID]
      try $0.enableIndividualLocalAccess()
      try $0.setLocalReadSources(a, for: firstID, previews: [.photos])
      try $0.setLocalReadSources(b, for: secondID, previews: [.immich])
    }
    try await unknown.verifyCatalog([])
    try await first.rejectAction("message_send", args: ["source": "messages"])
    try await first.rejectAction("items_list", args: ["source": "messages", "action": "send"])
    try await second.rejectAction("contacts_update", args: ["source": "contacts"])
    for (owner, peer, allowed, images) in [
      (first, second, a, Set([MCPSource.photos])), (second, first, b, Set([MCPSource.immich])),
    ] {
      let ownerID = owner.identity
      try await owner.verifyCatalog(allowed, previews: images)
      var ids = [MCPSource: String]()
      for source in allowed {
        let id = try await owner.list(source)
        ids[source] = id
        try await owner.verifyRead(source, id: id, preview: images.contains(source))
        for outsider in [peer, unknown] {
          _ = try await outsider.call("items_list", source, denied: true)
          _ = try await outsider.call("items_search", source, denied: true)
          _ = try await outsider.call("item_read", source, id: id, denied: true)
          if images.contains(source) {
            _ = try await outsider.call("photo_preview", source, id: id, denied: true)
            try await outsider.verifySheets(source, id: id, denied: true)
          }
        }
      }
      try env.policyStore.update { try $0.setLocalReadSources([], for: ownerID) }
      try await owner.verifyCatalog([])
      for (source, id) in ids {
        _ = try await owner.call("item_read", source, id: id, denied: true)
        if images.contains(source) {
          try await owner.verifySheets(source, id: id, denied: true)
        }
      }
      // Re-enabling reads alone must not restore previews or resurrect earlier IDs.
      try env.policyStore.update { try $0.setLocalReadSources(allowed, for: ownerID) }
      try await owner.verifyCatalog(allowed)
      for (source, id) in ids {
        _ = try await owner.call("item_read", source, id: id, denied: true)
        let fresh = try await owner.list(source)
        try await owner.verifyRead(source, id: fresh, preview: false)
      }
    }
    // Sharing the same source does not make references interchangeable.
    try env.policyStore.update {
      try $0.setLocalReadSources(b.union([.notes]), for: secondID)
    }
    let firstNote = try await first.list(.notes)
    let secondNote = try await second.list(.notes)
    try await first.verifyRead(.notes, id: firstNote, preview: false)
    try await second.verifyRead(.notes, id: secondNote, preview: false)
    _ = try await first.call("item_read", .notes, id: secondNote, denied: true)
    _ = try await second.call("item_read", .notes, id: firstNote, denied: true)
    // Both grants can render the same libraries. Each must still reject the other's IDs.
    let shared: Set<MCPSource> = [.photos, .immich]
    try env.policyStore.update {
      try $0.setLocalReadSources(shared, for: firstID, previews: shared)
      try $0.setLocalReadSources(shared, for: secondID, previews: shared)
    }
    for source in shared {
      let own = try await first.list(source)
      let peer = try await second.list(source)
      try await first.verifySheets(source, id: own, denied: false)
      try await second.verifySheets(source, id: peer, denied: false)
      _ = try await first.call("photos_contact_sheet", source, id: peer, denied: true)
      _ = try await second.call("photos_contact_sheet", source, id: own, denied: true)
    }
    first.close()
    second.close()
    unknown.close()
    for session in [first, second, unknown] { #expect(await session.finished()) }
  }
}
