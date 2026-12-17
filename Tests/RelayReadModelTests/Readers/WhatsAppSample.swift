#if os(macOS)
  import CryptoKit
  import Darwin
  import Foundation
  import Testing
  @testable import RelayReadModel

  // Only compiled into the test target. No code here can register a production layout.
  enum WhatsAppSampleFailure: String, Error {
    case directory, inputs, layout, discovery, metadata, detail, scope, transition, changed
  }

  struct WhatsAppSample {
    typealias Failure = WhatsAppSampleFailure
    let directory: URL
    private var info: URL { directory.appendingPathComponent("Info.plist") }
    private var before: URL { directory.appendingPathComponent("before.sqlite") }
    private var after: URL { directory.appendingPathComponent("after.sqlite") }

    init(path: String) throws {
      let prefix = "/private/tmp/relay-whatsapp-"
      guard path.hasPrefix(prefix), path.utf8.count == prefix.utf8.count + 36,
        UUID(uuidString: String(path.dropFirst(prefix.count))) != nil
      else { throw Failure.directory }
      directory = URL(fileURLWithPath: path, isDirectory: true)
    }

    // Insist on two quiescent test snapshots. No journals, sidecars, live store paths,
    // shared files or symlinks. Content hashes stay in this process.
    private func hashes() throws -> [SHA256.Digest] {
      var dir = stat()
      guard lstat(directory.path, &dir) == 0, dir.st_uid == getuid(),
        dir.st_mode & S_IFMT == S_IFDIR, dir.st_mode & 0o077 == 0
      else { throw Failure.directory }
      let urls = [info, before, after]
      let entries = try FileManager.default.contentsOfDirectory(atPath: directory.path)
      guard Set(entries) == Set(urls.map(\.lastPathComponent)) else { throw Failure.inputs }
      return try urls.map { url in
        let file = try ReaderPrivacy.regularFile(url)
        guard file.st_uid == getuid(), file.st_mode & 0o077 == 0 else { throw Failure.inputs }
        let bytes = try ReaderPrivacy.data(url, maxBytes: url == info ? 1_048_576 : 32 * 1_048_576)
        if url != info {
          guard bytes.count >= 100, bytes.starts(with: "SQLite format 3\0".utf8),
            bytes[18] == 1, bytes[19] == 1
          else { throw Failure.inputs }
        }
        return SHA256.hash(data: bytes)
      }
    }

    // Distinguish a surviving entry withheld by the reader from one the app removed.
    // Compare only indexed message identities. Never fetch the protected body.
    private func stillStored(_ key: String) throws -> Bool {
      guard let part = key.split(separator: "-").first, let id = Int64(part), id > 0 else {
        throw Failure.transition
      }
      func identity(_ url: URL) throws -> String? {
        let row = try ReadOnlyStore(url).rows(
          "SELECT ZCHATSESSION, ZSTANZAID FROM ZWAMESSAGE WHERE Z_PK=? LIMIT 1", [.int(id)]
        ).first
        guard let chat = row?.int("ZCHATSESSION"), let stanza = row?.string("ZSTANZAID") else {
          return nil
        }
        return ReaderPrivacy.key(String(chat), stanza)
      }
      guard let original = try identity(before) else { throw Failure.transition }
      return try identity(after) == original
    }

    func verify() async throws -> (layout: String, hiddenRows: Int) {
      let initial = try hashes()
      let layout = try WhatsAppReader.fingerprint(ReadOnlyStore(before), appInfo: info)
      guard try WhatsAppReader.fingerprint(ReadOnlyStore(after), appInfo: info) == layout
      else { throw Failure.layout }
      let first = WhatsAppReader(url: before, appInfo: info, verifiedLayouts: [layout])
      let second = WhatsAppReader(url: after, appInfo: info, verifiedLayouts: [layout])
      let old = try await verify(first, expected: Self.baseline)
      let new = try await verify(second, expected: Self.visible)
      var hiddenRows = 0
      for (text, record) in old {
        guard let id = record.resourceID else { throw Failure.detail }
        let request = ReaderFixture.request(.whatsapp, ids: [id], full: true)
        let current = try await second.read(rawRecordKey: record.rawRecordKey, request: request)
        if let retained = new[text] {
          guard retained == record, current?.payload == retained.payload else {
            throw Failure.transition
          }
        } else {
          guard current == nil else { throw Failure.transition }
          if try stillStored(record.rawRecordKey) { hiddenRows += 1 }
        }
      }
      guard try hashes() == initial else { throw Failure.changed }
      guard hiddenRows > 0 else { throw Failure.transition }
      return (layout, hiddenRows)
    }

    // Each test chat contains only these eligible markers. Extra records, hidden-only
    // conversations and missing positives are all failures, even on subsequent pages.
    static let visible = [
      "Cedar Park": ["fern lantern", "maple bench"],
      "Harbor Team": ["river stones"],
    ]
    static let baseline = [
      "Cedar Park": [
        "fern lantern", "maple bench", "orchid basket", "linden leaf", "meadow brook",
      ],
      "Harbor Team": ["river stones"],
      "Summit Ridge": ["poppy garden"],
    ]

    private func verify(_ reader: WhatsAppReader, expected: [String: [String]]) async throws
      -> [String: NormalizedSourceRecord]
    {
      let chats = try await reader.resources()
      guard chats.map(\.title).sorted() == expected.keys.sorted(),
        Set(chats.map(\.id)).count == chats.count
      else { throw Failure.discovery }
      var found = [String: NormalizedSourceRecord]()
      for chat in chats {
        guard let markers = expected[chat.title] else { throw Failure.discovery }
        let records = try await summaries(reader, chat: chat)
        let byTitle = try await reader.page(
          ReaderFixture.request(.whatsapp, ids: [chat.id], query: chat.title))
        guard records.count == markers.count, byTitle.records == records, byTitle.nextCursor == nil
        else { throw Failure.metadata }
        for record in records {
          let key = record.rawRecordKey
          let read = ReaderFixture.request(.whatsapp, ids: [chat.id], full: true)
          guard let item = try await reader.read(rawRecordKey: key, request: read),
            case .whatsapp(let kind, let sender, let direction, let body?) = item.payload,
            markers.contains(body), found[body] == nil, item.title == chat.title,
            item.resourceID == chat.id, item.timestamp == record.timestamp, !item.hasPreview
          else { throw Failure.detail }
          let group = chat.title == "Harbor Team"
          let outgoing = ["maple bench", "orchid basket", "linden leaf"].contains(body)
          guard kind == (group ? "group" : "direct"),
            direction == (outgoing ? "outgoing" : "incoming"),
            sender == (outgoing ? "Me" : (group ? "Group member" : chat.title))
          else { throw Failure.detail }
          guard record.snippet == sender, record.searchableFields == [sender],
            record.payload
              == .whatsapp(chatKind: kind, sender: sender, direction: direction, text: nil),
            item.snippet == sender, item.searchableFields == [sender, body]
          else { throw Failure.metadata }
          found[body] = item
          let other = ReaderFixture.request(
            .whatsapp, ids: Set(chats.map(\.id)).subtracting([chat.id]), full: true)
          let restricted = ReaderFixture.request(.whatsapp, ids: [chat.id])
          guard try await reader.read(rawRecordKey: key, request: other) == nil,
            try await reader.read(rawRecordKey: key, request: restricted) == nil
          else { throw Failure.scope }
        }
        try await checkMatching(reader, chat: chat, markers: markers, found: found)
      }
      return found
    }

    private func summaries(_ reader: WhatsAppReader, chat: MCPReaderResource) async throws
      -> [NormalizedSourceRecord]
    {
      var cursor: String?
      var snapshot: String?
      var rows = [NormalizedSourceRecord]()
      for _ in 0..<10 {
        let request = ReaderFixture.request(
          .whatsapp, ids: [chat.id], cursor: cursor, snapshot: snapshot, limit: 1)
        let page = try await reader.page(request)
        guard page.records.count <= 1 else { throw Failure.metadata }
        for record in page.records {
          guard record.title == chat.title, record.resourceID == chat.id, !record.hasPreview,
            record.timestamp != nil, case .whatsapp(_, _, _, nil) = record.payload
          else { throw Failure.metadata }
          rows.append(record)
        }
        guard let next = page.nextCursor else { return rows }
        cursor = next
        snapshot = page.snapshot
      }
      throw Failure.metadata
    }

    private func checkMatching(
      _ reader: WhatsAppReader, chat: MCPReaderResource, markers: [String],
      found: [String: NormalizedSourceRecord]
    ) async throws {
      for query in Self.baseline.values.flatMap({ $0 }) + ["willow pond", "coral reef"] {
        for full in [false, true] {
          let request = ReaderFixture.request(.whatsapp, ids: [chat.id], full: full, query: query)
          let matches = try await reader.page(request)
          guard matches.nextCursor == nil else { throw Failure.scope }
          if full && markers.contains(query) {
            guard let item = found[query], matches.records == [item] else { throw Failure.scope }
          } else {
            guard matches.records.isEmpty else { throw Failure.scope }
          }
        }
      }
    }
  }

  // The wrapper requires a success receipt. Ordinary test runs never look for samples.
  struct WhatsAppOfflineCheck {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MAC_RELAY_WHATSAPP_SAMPLE"] != nil))
    func operatorSuppliedSnapshots() async {
      guard let path = ProcessInfo.processInfo.environment["MAC_RELAY_WHATSAPP_SAMPLE"] else {
        return
      }
      do {
        let (layout, hidden) = try await WhatsAppSample(path: path).verify()
        print(
          "WHATSAPP_SAMPLE_PASS candidate=\(layout) visible=7 retained=3 "
            + "storedHidden=\(hidden) missingOrReplaced=\(4 - hidden)")
      } catch let error as WhatsAppSampleFailure {
        Issue.record("WhatsApp sample rejected at \(error.rawValue)")
      } catch {
        Issue.record("WhatsApp sample unavailable or incompatible")
      }
    }
  }
#endif
