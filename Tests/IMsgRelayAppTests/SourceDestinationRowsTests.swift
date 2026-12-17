import RelayCore
import Testing

@testable import IMsgRelayApp

struct SourceDestinationRowsTests {
  private func choice(
    from source: CopyEndpoint, to destination: CopyEndpoint,
    configured: Bool = true, paused: Bool = false, issues: [String] = []
  ) -> RouteChoice {
    let target: EditorTarget
    if case .google(let account) = destination {
      target = EditorTarget(.messagesGmail, account)
    } else if case .storage(let id) = destination, let archive = source.archiveSource {
      target = EditorTarget(archive: archive, storageID: id)
    } else {
      target = EditorTarget(.destinations)
    }
    return RouteChoice(
      id: CopyRoute(from: source, to: destination), title: "Shared label", scope: "Scope",
      configured: configured, blockers: issues, target: target,
      google: target.section == .messagesGmail,
      paused: paused)
  }

  @Test func outgoingOnlyAndAccountSpecific() throws {
    let outgoing = choice(from: .contacts, to: .google("primary"))
    let incoming = choice(from: .google("primary"), to: .contacts)
    let row = try #require(SourceDestinationRow(outgoing, from: .contacts, name: "Home"))
    #expect(row.id == outgoing.id)
    #expect(row.target == EditorTarget(.messagesGmail, "primary"))
    #expect(row.detail.contains("Update Google Contacts"))
    #expect(SourceDestinationRow(incoming, from: .contacts, name: "Home") == nil)
    let reverseImport = choice(from: .storage("library"), to: .photos)
    #expect(SourceDestinationRow(reverseImport, from: .photos, name: "Home") == nil)
    let incompatible = choice(from: .messages, to: .storage("library"))
    #expect(SourceDestinationRow(incompatible, from: .messages, name: "Home") == nil)
  }

  @Test func destinationFilterDistinguishesOffBlockedAndAllowed() throws {
    let permitted = try #require(
      SourceDestinationRow(
        choice(from: .messages, to: .google("one")), from: .messages, name: "Family"))
    let off = try #require(
      SourceDestinationRow(
        choice(from: .messages, to: .google("two"), configured: false),
        from: .messages, name: "Family"))
    let blocked = try #require(
      SourceDestinationRow(
        choice(from: .voicemail, to: .google("one"), issues: ["Sign in."]),
        from: .voicemail, name: "Family"))
    #expect(permitted.id != off.id)
    #expect(permitted.target != off.target)
    #expect(permitted.matches(.init(query: "  famILY ", status: .allowed)))
    #expect(!permitted.matches(.init(query: "work")))
    #expect(!permitted.matches(.init(status: .off)))
    #expect(off.matches(.init(query: "Gmail", status: .off)))
    #expect(blocked.matches(.init(query: "voicemail", status: .review)))
    #expect(!blocked.matches(.init(status: .allowed)))
    let pending = try #require(
      SourceDestinationRow(
        choice(from: .voicemail, to: .google("one")), from: .voicemail, name: "Home",
        voicemailStatus: VoicemailFlowStatus(badge: "Review", guidance: "Choose audio.")))
    #expect(pending.status == .review)
  }

  @Test func storagePreservesExactTargetAndBothTypesOfPause() throws {
    let one = choice(from: .photos, to: .storage("first"), paused: true)
    let two = choice(from: .photos, to: .storage("second"))
    let paused = try #require(SourceDestinationRow(one, from: .photos, name: "Library"))
    let backup = try #require(
      SourceDestinationRow(two, from: .photos, name: "Library", paused: true))
    #expect(paused.id != backup.id)
    #expect(paused.target == EditorTarget(archive: .photos, storageID: "first"))
    #expect(backup.target == EditorTarget(archive: .photos, storageID: "second"))
    for row in [paused, backup] {
      #expect(row.matches(.init(query: "paused", status: .review)))
      #expect(!row.matches(.init(status: .allowed)))
    }
    let manual = try #require(
      SourceDestinationRow(
        choice(from: .notes, to: .storage("backup")), from: .notes, name: "NAS"))
    #expect(manual.matches(.init(query: "manual", status: .allowed)))
  }
}
