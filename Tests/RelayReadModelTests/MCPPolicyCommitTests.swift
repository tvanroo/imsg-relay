import Foundation
import Testing

@testable import RelayReadModel

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

@Suite("Local policy defaults and concurrent saves")
struct MCPPolicyCommitTests {
  private let folder = FileManager.default.temporaryDirectory
    .appendingPathComponent(UUID().uuidString, isDirectory: true)
  private var file: URL { folder.appendingPathComponent("policy.json") }

  @Test func firstRunStartsSeparateWithoutWritingUntilSave() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let app = MCPPolicyStore(fileURL: file, individualAccessByDefault: true)
    #expect(app.snapshot().usesIndividualLocalAccess)
    #expect(app.freshSnapshot().usesIndividualLocalAccess)
    #expect(!app.lastLoadWasCorrupt)
    #expect(!FileManager.default.fileExists(atPath: folder.path))

    let saved = try app.setLocalEnabled(.messages, enabled: true)
    #expect(saved.usesIndividualLocalAccess)
    #expect(!saved.isAllowed(source: .messages, for: .local))
    let assistant = MCPAssistantIdentity.local(token: UUID().uuidString)
    let connected = try app.update { $0.localAssistants["client"] = assistant }
    #expect(connected.localReadSources(for: assistant).isEmpty)
    #expect(MCPPolicyStore(fileURL: file).snapshot() == connected)
  }

  @Test(arguments: [true, false])
  func validSharedSettingsSurviveEvenWhenEmpty(enabled: Bool) throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let legacy = MCPPolicyStore(fileURL: file)
    let saved = try legacy.setLocalEnabled(.notes, enabled: enabled)
    #expect(!saved.usesIndividualLocalAccess)
    let bytes = try Data(contentsOf: file)
    let app = MCPPolicyStore(fileURL: file, individualAccessByDefault: true)
    #expect(app.snapshot() == saved)
    #expect(app.reload() == saved)
    #expect(app.snapshot().isAllowed(source: .notes, for: .local) == enabled)
    #expect(try Data(contentsOf: file) == bytes)
    #expect(try !app.setLocalEnabled(.messages, enabled: true).usesIndividualLocalAccess)
  }

  @Test(arguments: [true, false])
  func recoveryStartsSeparateAndEmpty(corrupt: Bool) throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let app = MCPPolicyStore(fileURL: file, individualAccessByDefault: true)
    let legacy = MCPPolicyStore(fileURL: file)
    try legacy.setLocalEnabled(.notes, enabled: true)
    #expect(app.reload().isAllowed(source: .notes, for: .local))
    let broken = Data("invalid".utf8)
    if corrupt {
      try broken.write(to: file)
    } else {
      try FileManager.default.removeItem(at: file)
    }
    #expect(throws: MCPErrorPayload.consentChanged()) {
      try app.setLocalEnabled(.messages, enabled: true)
    }
    let fresh = MCPPolicyStore(fileURL: file, individualAccessByDefault: true)
    #expect(fresh.snapshot().usesIndividualLocalAccess)
    #expect(fresh.snapshot().local.isEmpty)
    #expect(fresh.lastLoadWasCorrupt == corrupt)
    #expect(app.snapshot() == fresh.snapshot())
    #expect(app.reload() == fresh.snapshot())
    if corrupt {
      #expect(try Data(contentsOf: file) == broken)
    } else {
      #expect(!FileManager.default.fileExists(atPath: file.path))
    }
    let repaired = try app.setLocalEnabled(.messages, enabled: true)
    #expect(!app.lastLoadWasCorrupt)
    #expect(repaired.usesIndividualLocalAccess)
    #expect(!repaired.isAllowed(source: .messages, for: .local))
    #expect(legacy.reload() == repaired)
  }

  @Test func busyWriterLeavesDiskUnchangedAndAllowsRetry() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let app = MCPPolicyStore(fileURL: file, individualAccessByDefault: true)
    let saved = try app.setLocalEnabled(.messages, enabled: true)
    let lockURL = folder.appendingPathComponent(".policy.json.lock")
    #expect(!FileManager.default.fileExists(atPath: lockURL.path))
    let writer = open(lockURL.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    try #require(writer >= 0)
    defer { _ = close(writer) }
    try #require(flock(writer, LOCK_EX | LOCK_NB) == 0)
    #expect(throws: MCPErrorPayload.consentChanged()) {
      try app.setLocalEnabled(.notes, enabled: true)
    }
    #expect(app.reload() == saved)
    let sibling = MCPPolicyStore(fileURL: folder.appendingPathComponent("other.json"))
    let independent = try sibling.setLocalEnabled(.contacts, enabled: true)
    #expect(independent.local == [.contacts])
    try #require(flock(writer, LOCK_UN) == 0)
    let retried = try app.setLocalEnabled(.notes, enabled: true)
    #expect(retried.local == [.messages, .notes])
    #expect(retried.localReadSources(for: nil).isEmpty)
    #expect(!FileManager.default.fileExists(atPath: lockURL.path))
  }

  @Test func symbolicLockDoesNotOverwriteAnotherFile() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let target = folder.appendingPathComponent("another-file")
    try Data("untouched".utf8).write(to: target)
    try FileManager.default.createSymbolicLink(
      at: folder.appendingPathComponent(".policy.json.lock"), withDestinationURL: target)
    let app = MCPPolicyStore(fileURL: file, individualAccessByDefault: true)
    #expect(throws: (any Error).self) { try app.setLocalEnabled(.messages, enabled: true) }
    #expect(try Data(contentsOf: target) == Data("untouched".utf8))
    #expect(!FileManager.default.fileExists(atPath: file.path))
  }

  @Test func concurrentRevokeWinsEvenWithSameVersion() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let editor = MCPPolicyStore(fileURL: file)
    let assistant = MCPAssistantIdentity.local(token: UUID().uuidString)
    let before = try editor.update {
      $0.local = [.notes]
      $0.localAssistants["client"] = assistant
      try $0.enableIndividualLocalAccess()
    }
    #expect(before.localReadSources(for: assistant) == [.notes])

    let other = MCPPolicyStore(fileURL: file)
    #expect(throws: MCPErrorPayload.consentChanged()) {
      try editor.update { draft in
        draft.local.insert(.messages)
        // Interleave a second process's save between the first read and commit.
        try other.update { try $0.setLocalReadSources([], for: assistant) }
      }
    }
    let revoked = other.snapshot()
    #expect(revoked.policyVersion == before.policyVersion)
    #expect(revoked.localReadSources(for: assistant).isEmpty)
    #expect(editor.snapshot() == revoked)
    #expect(other.reload() == revoked)
    let retry = try editor.setLocalEnabled(.messages, enabled: true)
    #expect(retry.local == [.notes, .messages])
    #expect(retry.localReadSources(for: assistant).isEmpty)
  }
}
