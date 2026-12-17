import Foundation
import IMsgRelayCore
import RelayReadModel
import Testing

@testable import IMsgRelayApp

struct GoogleEditTests {
  enum SyntheticFailure: Error { case settings }

  @Test func editsKeepActivationAndNewAccountsStayOff() {
    for prior in [nil, false, true] as [Bool?] {
      var draft = GoogleDestination(isEnabled: prior != true)
      draft.hasVoicemail = true
      draft.preserveActivation(from: prior.map { GoogleDestination(isEnabled: $0) })
      #expect(draft.isEnabled == (prior == true))
      #expect(draft.sendVoicemail)
      draft.hasVoicemail = false
      draft.preserveActivation(from: draft)
      #expect(!draft.sendVoicemail)
      #expect(draft.isEnabled == (prior == true))
    }
  }

  @Test func failedSavesRestoreBothAccountStores() throws {
    let original = InMemorySecretStore()
    let other = InMemorySecretStore()
    let outer = GoogleAccountEdits(original)
    let inner = GoogleAccountEdits(other)
    try original.saveSecret(Data([1]), account: "example")
    try outer.saveSecret(Data([2]), account: "example")
    try inner.saveSecret(Data([3]), account: "example")
    #expect(try original.loadSecret(account: "example") == Data([1]))
    #expect(try other.loadSecret(account: "example") == nil)
    #expect(throws: SyntheticFailure.self) {
      try outer.commit { try inner.commit { throw SyntheticFailure.settings } }
    }
    #expect(try original.loadSecret(account: "example") == Data([1]))
    #expect(try other.loadSecret(account: "example") == nil)
    try outer.saveSecret(Data([4]), account: "example")
    try outer.commit {}
    #expect(try original.loadSecret(account: "example") == Data([4]))
  }

  @MainActor @Test func permissionAloneDoesNotStartLegacyVoicemail() {
    let controller = VoicemailGmailController()
    var account = GoogleDestination(isEnabled: true)
    account.config.userEmail = "synthetic@example.invalid"
    account.hasVoicemail = true
    #expect(!controller.selection(for: account).hasVoicemail)
    account.preserveActivation(from: account)
    #expect(controller.selection(for: account).hasVoicemail)
    let failure = VoicemailGmailController.recovery(VoicemailKeyError.locked, preparing: true)
    #expect(failure.contains("Unlock"))
    #expect(!failure.contains("Gmail"))
  }

  @Test func initialSetupDoesNotResetHistory() throws {
    let current = VoicemailCopyConsent(reviewAudio: false, needsSetup: true)
    let ready = current.ready()
    #expect(ready.revision == current.revision && ready.since == current.since)
    #expect(ready.needsSetup == nil)
    let saved = try JSONEncoder().encode(ready)
    #expect(try JSONDecoder().decode(VoicemailCopyConsent.self, from: saved).needsSetup == nil)
  }

  @Test func voicemailOptInChecksTheTransportWithoutBlockingMessageDelivery() {
    var messages = GoogleDestination()
    messages.config.userEmail = "synthetic@example.invalid"
    messages.config.relayIMessages = true
    messages.config.gmailTransport = .imapAppPassword
    messages.config.imapHost = "mail.example.invalid"
    #expect(messages.voicemailEditIssue(previousSelection: nil) == nil)
    var optedIn = messages
    optedIn.hasVoicemail = true
    #expect(optedIn.voicemailEditIssue(previousSelection: nil)?.contains("993") == true)
    #expect(
      optedIn.voicemailEditIssue(previousSelection: messages)?.contains("turn off Voicemail")
        == true)
    optedIn.config.imapHost = "IMAP.GMAIL.COM"
    optedIn.config.imapPort = 993
    #expect(optedIn.voicemailEditIssue(previousSelection: messages) == nil)
    optedIn.config.imapPort = 143
    #expect(optedIn.voicemailEditIssue(previousSelection: messages) != nil)
    optedIn.config.gmailTransport = .gmailAPI
    #expect(optedIn.voicemailEditIssue(previousSelection: messages) == nil)
    optedIn.config.voicemailLabel = optedIn.config.rootLabel
    #expect(optedIn.voicemailEditIssue(previousSelection: messages) != nil)
  }

  @Test func blockedVoicemailCanBeDisabledOrLeftAloneWhenEditingOtherSettings() {
    var old = GoogleDestination(isEnabled: true)
    old.config.userEmail = "synthetic@example.invalid"
    old.config.gmailTransport = .imapAppPassword
    old.config.relayIMessages = true
    old.config.imapHost = "mail.example.invalid"
    old.hasVoicemail = true
    old.sendVoicemail = true
    var edited = old
    edited.name = "New name"
    #expect(edited.voicemailEditIssue(previousSelection: old) == nil)
    #expect(edited.config.voicemailTransportIssue(primary: false) != nil)
    edited.config.imapHost = "another.example.invalid"
    #expect(edited.voicemailEditIssue(previousSelection: old) != nil)
    edited = old
    edited.config.voicemailLabel = "Incoming calls"
    #expect(edited.voicemailEditIssue(previousSelection: old) != nil)
    edited.hasVoicemail = false
    #expect(edited.voicemailEditIssue(previousSelection: old) == nil)
    edited = old
    edited.config.imapHost = "imap.gmail.com"
    edited.config.imapPort = 993
    #expect(edited.voicemailEditIssue(previousSelection: old) == nil)
  }

  @MainActor @Test func legacyPermissionDoesNotBypassVoicemailOptInChecks() throws {
    let suite = "GoogleEditTests." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let controller = VoicemailGmailController(defaults: defaults)
    var old = GoogleDestination()
    old.config.userEmail = "synthetic@example.invalid"
    old.config.gmailTransport = .imapAppPassword
    old.config.imapHost = "mail.example.invalid"
    old.hasVoicemail = true
    let previous = controller.selection(for: old)
    #expect(!previous.hasVoicemail)
    var candidate = previous
    candidate.hasVoicemail = true
    #expect(candidate.voicemailEditIssue(previousSelection: previous) != nil)
  }
}
