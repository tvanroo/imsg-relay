#if os(macOS)
  import Foundation
  import IMsgRelayCore
  import Testing
  @testable import RelayReadModel

  private actor MailboxPermission {
    var granted = true
    var labelRequests = 0
    var imports = 0
    func revokeAfterLabels() {
      labelRequests += 1
      granted = false
    }
    func attemptedInsert() { imports += 1 }
  }

  private struct RevokedMailbox: GmailAPIClient {
    let checks: VoicemailGmailArchive.WriteChecks
    let permission: MailboxPermission

    func ensureLabels(names: [String], clientID: String) async throws -> [String: String] {
      try await checks.beforeMetadata()
      await permission.revokeAfterLabels()
      return ["Voicemail": "label"]
    }

    func importMessage(rawMime: Data, labelIDs: [String], threadID: String?, clientID: String)
      async throws -> GmailImportResult
    {
      await permission.attemptedInsert()
      try await checks.beforeInsert()
      return GmailImportResult(messageID: "copy", threadID: "thread")
    }
  }

  struct VoicemailWritePermissionTests {
    @Test(arguments: [true, false])
    func changedRecordingOrRevokedDestinationDoesNotReserveDelivery(replaceAudio: Bool) async throws
    {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      let permission = MailboxPermission()
      let consent = VoicemailCopyConsent(since: .distantPast, reviewAudio: false)
      let path = fixture.root.appendingPathComponent("Copies")
      let archive = try VoicemailGmailArchive(
        email: "fixture@example.test", source: fixture.source, key: fixture.key,
        directory: path, creating: true,
        lookup: { item in
          if replaceAudio, let url = item.audioURL {
            do {
              try Data("changed fixture audio".utf8).write(to: url, options: .atomic)
            } catch {
              Issue.record("Could not replace synthetic voicemail")
            }
          }
          return (nil, false, false)
        })
      await #expect(throws: VoicemailGmailArchive.Failure.self) {
        _ = try await archive.reconcile(
          consent: consent, clientID: "fixture",
          transport: { RevokedMailbox(checks: $0, permission: permission) },
          allowed: { await permission.granted })
      }
      #expect(await permission.labelRequests == (replaceAudio ? 0 : 1))
      #expect(await permission.imports == 0)
      // An aborted metadata operation must leave this record eligible after restart.
      let restarted = try VoicemailGmailArchive(
        email: "fixture@example.test", source: fixture.source, key: fixture.key,
        directory: path, creating: false, lookup: { _ in (nil, false, false) })
      let retry = MailboxPermission()
      await #expect(throws: VoicemailGmailArchive.Failure.self) {
        _ = try await restarted.reconcile(
          consent: consent, clientID: "fixture",
          transport: { RevokedMailbox(checks: $0, permission: retry) },
          allowed: { await retry.granted })
      }
      #expect(await retry.labelRequests == 1)
      #expect(await retry.imports == 0)
    }
  }
#endif
