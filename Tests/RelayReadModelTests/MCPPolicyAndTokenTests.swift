import CryptoKit
import Darwin
import Foundation
import Testing

@testable import RelayReadModel

private final class TestClock: @unchecked Sendable {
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

@Suite("MCP Policy Store & Token Codec Tests")
struct MCPPolicyAndTokenTests {
  private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("mr-policy-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  @Test("Missing policy file defaults to closed empty policy")
  func missingFileFailsClosed() throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let store = MCPPolicyStore(fileURL: temp.appendingPathComponent("mcp-policy.json"))
    let snap = store.snapshot()
    #expect(snap == .empty)
    #expect(snap.policyVersion == 1)
    #expect(snap.local.isEmpty)
    #expect(snap.remote.isEmpty)
    #expect(snap.photoPreviewAllowed == false)
    #expect(snap.gmailFallbackActive == false)
    #expect(store.lastLoadWasCorrupt == false)
  }

  @Test("Corrupt or invalid policy file fails closed to empty policy")
  func corruptFileFailsClosed() throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let fileURL = temp.appendingPathComponent("mcp-policy.json")
    try Data("{not valid json".utf8).write(to: fileURL)

    let store = MCPPolicyStore(fileURL: fileURL)
    #expect(store.snapshot() == .empty)
    #expect(store.lastLoadWasCorrupt == true)

    // policyVersion < 1 is also rejected fail-closed.
    let badVersionJSON = """
      {"policyVersion":0,"local":["messages"],"remote":["messages"],\
      "photoPreviewAllowed":true,"sourceVersions":{},"gmailFallbackActive":false}
      """
    try Data(badVersionJSON.utf8).write(to: fileURL)
    let reloaded = store.reload()
    #expect(reloaded == .empty)
    #expect(store.lastLoadWasCorrupt == true)
  }

  @Test("Atomic persistence writes 0600 file and enforces remote subset invariant")
  func atomicPersistenceAndSubsetInvariant() throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let fileURL = temp.appendingPathComponent("mcp-policy.json")
    let store = MCPPolicyStore(fileURL: fileURL)

    // Attempting to enable remote without local keeps remote empty.
    let afterRemoteOnly = try store.setRemoteEnabled(.photos, enabled: true)
    #expect(afterRemoteOnly.remote.isEmpty)

    // Enable local + remote + preview.
    try store.setLocalEnabled(.messages, enabled: true)
    try store.setLocalEnabled(.photos, enabled: true)
    try store.setRemoteEnabled(.messages, enabled: true)
    try store.setRemoteEnabled(.photos, enabled: true)
    let beforeRevoke = try store.setPhotoPreviewAllowed(true)

    #expect(beforeRevoke.local == [.messages, .photos])
    #expect(beforeRevoke.remote == [.messages, .photos])
    #expect(beforeRevoke.photoPreviewAllowed == true)
    #expect(beforeRevoke.policyVersion > 1)
    #expect((beforeRevoke.sourceVersions[MCPSource.photos.rawValue] ?? 0) >= 2)

    // Check POSIX 0600 permissions and no leftover temp files.
    let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
    let posixPerms = (attrs[.posixPermissions] as? NSNumber)?.intValue
    #expect(posixPerms == 0o600)
    let dirItems = try FileManager.default.contentsOfDirectory(atPath: temp.path)
    #expect(dirItems == ["mcp-policy.json"])

    // Reload from disk in a fresh store instance.
    let freshStore = MCPPolicyStore(fileURL: fileURL)
    #expect(freshStore.snapshot() == beforeRevoke)
    #expect(freshStore.lastLoadWasCorrupt == false)

    // Disabling a source in local atomically removes it from remote and bumps versions.
    let prevPhotoVer = beforeRevoke.sourceVersions[MCPSource.photos.rawValue] ?? 0
    let afterRevoke = try freshStore.setLocalEnabled(.photos, enabled: false)
    #expect(afterRevoke.local == [.messages])
    #expect(afterRevoke.remote == [.messages])
    #expect(afterRevoke.policyVersion == beforeRevoke.policyVersion + 1)
    #expect(afterRevoke.sourceVersions[MCPSource.photos.rawValue] == prevPhotoVer + 1)
  }

  @Test("Cursor encoding, length/charset bounds, TTL 300s, and mismatch rejection")
  func cursorLifecycleAndSecurity() throws {
    let clock = TestClock(Date(timeIntervalSince1970: 1_765_740_000))
    let codec = MCPTokenCodec(key: SymmetricKey(size: .bits256), now: { clock.now() })
    let caller = MCPCallerKind.remote(
      grantID: "grant-1", approvedSources: [.messages], previewAllowed: false)

    let cursor = try codec.encodeCursor(
      source: .messages,
      query: "café",
      snapshotTime: clock.now(),
      caller: caller,
      policyVersion: 3,
      lastTimestampMicros: 1_765_740_000_000_000,
      lastKey: "1:42"
    )

    #expect(cursor.count >= 16 && cursor.count <= 512)
    #expect(cursor.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })

    let decoded = try codec.decodeCursor(
      cursor,
      expectedSource: .messages,
      expectedQuery: "cafe\u{0301}",  // NFC/NFD canonical equivalence
      expectedCaller: caller,
      expectedPolicyVersion: 3
    )
    #expect(decoded.source == .messages)
    #expect(decoded.policyVersion == 3)
    #expect(decoded.lastTimestampMicros == 1_765_740_000_000_000)

    // Reject caller mismatch.
    #expect(throws: MCPTokenError.callerMismatch) {
      _ = try codec.decodeCursor(
        cursor,
        expectedSource: .messages,
        expectedQuery: "café",
        expectedCaller: .local,
        expectedPolicyVersion: 3
      )
    }

    // Reject source mismatch.
    #expect(throws: MCPTokenError.sourceMismatch) {
      _ = try codec.decodeCursor(
        cursor,
        expectedSource: .notes,
        expectedQuery: "café",
        expectedCaller: caller,
        expectedPolicyVersion: 3
      )
    }

    // Reject query mismatch.
    #expect(throws: MCPTokenError.queryMismatch) {
      _ = try codec.decodeCursor(
        cursor,
        expectedSource: .messages,
        expectedQuery: "other",
        expectedCaller: caller,
        expectedPolicyVersion: 3
      )
    }

    // Reject policyVersion mismatch.
    #expect(throws: MCPTokenError.policyVersionMismatch) {
      _ = try codec.decodeCursor(
        cursor,
        expectedSource: .messages,
        expectedQuery: "café",
        expectedCaller: caller,
        expectedPolicyVersion: 4
      )
    }

    // Reject tampered token (both ciphertext tamper and non-canonical tail bits).
    let midIdx = cursor.index(cursor.startIndex, offsetBy: cursor.count / 2)
    let flippedChar: Character = cursor[midIdx] == "A" ? "B" : "A"
    var tamperedChars = Array(cursor)
    tamperedChars[cursor.count / 2] = flippedChar
    let tampered = String(tamperedChars)
    #expect(throws: MCPTokenError.decryptionFailed) {
      _ = try codec.decodeCursor(
        tampered,
        expectedSource: .messages,
        expectedQuery: "café",
        expectedCaller: caller,
        expectedPolicyVersion: 3
      )
    }

    // Reject expiration after 300s.
    clock.advance(by: 301)
    #expect(throws: MCPTokenError.expired) {
      _ = try codec.decodeCursor(
        cursor,
        expectedSource: .messages,
        expectedQuery: "café",
        expectedCaller: caller,
        expectedPolicyVersion: 3
      )
    }
  }

  @Test("Scoped opaque item ID bounds, hiding raw keys, TTL 900s, and long-key digest fallback")
  func itemIDLifecycleAndBounds() throws {
    let clock = TestClock(Date(timeIntervalSince1970: 1_765_740_000))
    let codec = MCPTokenCodec(key: SymmetricKey(size: .bits256), now: { clock.now() })
    let callerA = MCPCallerKind.remote(
      grantID: "grant-A", approvedSources: [.photos, .voiceMemos], previewAllowed: true)
    let callerB = MCPCallerKind.remote(
      grantID: "grant-B", approvedSources: [.photos, .voiceMemos], previewAllowed: true)

    let rawRowKey = "secret-rowid-987654"
    let idShort = try codec.encodeItemID(
      source: .messages, rawRecordKey: rawRowKey, caller: callerA, policyVersion: 2)
    #expect(idShort.count >= 22 && idShort.count <= 160)
    #expect(!idShort.contains("987654"))
    #expect(idShort.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })

    let decodedShort = try codec.decodeItemID(
      idShort, expectedSource: .messages, expectedCaller: callerA, expectedPolicyVersion: 2)
    #expect(decodedShort.keyMatch.matches(rawRowKey))
    #expect(!decodedShort.keyMatch.matches("other"))

    // Long record key (> 58 UTF-8 bytes) stays <= 160 chars and still matches by SHA-256 digest.
    let longKey = String(repeating: "voice-memo-conference-recording-", count: 4) + ".m4a"
    let idLong = try codec.encodeItemID(
      source: .voiceMemos, rawRecordKey: longKey, caller: callerA, policyVersion: 2)
    #expect(idLong.count >= 22 && idLong.count <= 160)
    let decodedLong = try codec.decodeItemID(
      idLong, expectedSource: .voiceMemos, expectedCaller: callerA, expectedPolicyVersion: 2)
    #expect(decodedLong.keyMatch.matches(longKey))

    // Caller mismatch rejected.
    #expect(throws: MCPTokenError.callerMismatch) {
      _ = try codec.decodeItemID(
        idShort, expectedSource: .messages, expectedCaller: callerB, expectedPolicyVersion: 2)
    }

    // Expiration after 900s.
    clock.advance(by: 901)
    #expect(throws: MCPTokenError.expired) {
      _ = try codec.decodeItemID(
        idShort, expectedSource: .messages, expectedCaller: callerA, expectedPolicyVersion: 2)
    }
  }

  @Test("Unicode-safe truncation and explicit null JSON encoding")
  func unicodeTruncationAndSchemaSerialization() throws {
    let family = "👨‍👩‍👧‍👦"
    let combined = "\(family)ab"
    let r1 = truncateUTF8OrChars(combined, maxCharacters: 2)
    #expect(r1.text == "\(family)a")
    #expect(r1.truncated == true)

    let r2 = truncateUTF8OrChars(combined, maxCharacters: 3)
    #expect(r2.text == combined)
    #expect(r2.truncated == false)

    // UTF-8 byte boundary truncation never splits multi-byte sequence.
    let rBytes = truncateUTF8OrChars("ééé", maxCharacters: 10, maxUTF8Bytes: 5)
    #expect(rBytes.text == "éé")
    #expect(rBytes.truncated == true)
    #expect(rBytes.text.utf8.count == 4)

    // Verify required nullable keys serialize as explicit JSON null.
    let errData = try JSONEncoder().encode(MCPErrorPayload.sourceDenied())
    let errObj = try #require(JSONSerialization.jsonObject(with: errData) as? [String: Any])
    #expect(errObj["retryAfterSeconds"] is NSNull)
    #expect(errObj["code"] as? String == "SOURCE_DENIED")

    let pageData = try JSONEncoder().encode(MCPItemsPage(items: [], nextCursor: nil))
    let pageObj = try #require(JSONSerialization.jsonObject(with: pageData) as? [String: Any])
    #expect(pageObj["nextCursor"] is NSNull)

    let detail = MCPItemDetail.voiceMemos(
      MCPVoiceMemoDetail(
        id: String(repeating: "a", count: 24),
        when: nil,
        title: "Memo",
        snippet: "Duration: 10s",
        durationMs: 10_000,
        transcript: nil,
        truncated: false
      )
    )
    let detailData = try JSONEncoder().encode(MCPItemReadResponse(item: detail))
    let detailObj = try #require(JSONSerialization.jsonObject(with: detailData) as? [String: Any])
    let itemObj = try #require(detailObj["item"] as? [String: Any])
    #expect(itemObj["when"] is NSNull)
    #expect(itemObj["transcript"] is NSNull)
    #expect(itemObj["source"] as? String == "voice_memos")
  }
}

extension MCPPolicyAndTokenTests {
  @Test("An unreadable policy cannot retain first-version grants", arguments: [false, true])
  func firstVersionRevocation(remote: Bool) async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }
    let file = temp.appendingPathComponent("mcp-policy.json")
    let legacy = MCPPolicySnapshot(policyVersion: 1, local: [.messages], remote: [.messages])
    try JSONEncoder().encode(legacy).write(to: file)
    let store = MCPPolicyStore(fileURL: file)
    let caller: MCPCallerKind =
      remote
      ? .remote(grantID: "grant", approvedSources: [.messages], previewAllowed: false)
      : .local
    let service = LiveReadModelService(
      policyStore: store, fixtureBackend: InMemoryFixtureReadBackend())
    #expect(store.snapshot().isAllowed(source: .messages, for: caller))
    let check = service.makeReturnCheck(caller: caller)
    try Data("{".utf8).write(to: file, options: .atomic)
    #expect(store.reload().policyVersion == legacy.policyVersion)
    #expect(store.lastLoadWasCorrupt)
    await #expect(throws: MCPErrorPayload.consentChanged()) { try await check() }
  }

  @Test("Same-version edits are compared within the caller’s effective access")
  func sameVersionScope() throws {
    let preview = MCPPolicySnapshot(
      local: [.photos, .notes], remote: [.photos, .notes], photoPreviewAllowed: true)
    let remote = MCPCallerKind.remote(
      grantID: "grant", approvedSources: [.photos], previewAllowed: true)
    var changed = preview
    changed.remote.remove(.notes)
    #expect(changed.preservesAccess(of: preview, for: remote))
    changed.remote.remove(.photos)
    #expect(!changed.preservesAccess(of: preview, for: remote))
    #expect(changed.preservesAccess(of: preview, for: .local))
    changed = preview
    changed.photoPreviewAllowed = false
    #expect(!changed.preservesAccess(of: preview, for: remote))

    let token = UUID().uuidString
    let caller = MCPCallerKind.localAssistant(id: token, catalogRevision: .expanded)
    let assistant = MCPAssistantIdentity.local(token: token)
    var scoped = MCPPolicySnapshot(local: [.mail], localContentSources: [.mail])
    scoped.grants[assistant] = MCPAssistantGrant(
      revision: 1,
      selections: [.mail: MCPResourceSelection(resourceIDs: ["A"], canReadContent: true)])
    changed = scoped
    changed.grants[assistant]?.selections[.mail]?.resourceIDs = ["B"]
    #expect(!changed.preservesAccess(of: scoped, for: caller))
    #expect(changed.preservesAccess(of: scoped, for: .local))
  }
}
