import Foundation
import IMsgRelayCore
import Testing

@testable import IMsgRelayApp

struct GmailGuidePromptTests {
  @Test func offersEachMessagesInboxAndOnlyCopiesItsLabel() throws {
    let primary = RelayConfig(userEmail: "primary@example.invalid", rootLabel: "Work")
    let personal = GoogleDestination(
      name: "Private account",
      config: RelayConfig(
        userEmail: "other@example.invalid", oauthClientID: "fixture-client",
        relayIMessages: false, relaySMS: true, rootLabel: "Familiar/家族 Texts",
        addServiceSublabels: false))
    var voicemail = GoogleDestination()
    voicemail.config.userEmail = "voicemail@example.invalid"
    voicemail.hasVoicemail = true
    let choices = GmailGuidePrompt.choices(primary: primary, additional: [voicemail, personal])
    #expect(choices.map(\.inbox) == [primary.userEmail, personal.config.userEmail])
    let example = try #require(choices.last?.text)
    #expect(example.contains("Familiar/家族 Texts"))
    #expect(example.contains("read-only"))
    for excluded in ["Work", "Private account", "@", "fixture-client", "/SMS", "/Group"] {
      #expect(!example.contains(excluded))
    }
    var renamed = personal
    renamed.config.rootLabel = "Changed"
    let updated = GmailGuidePrompt.choices(primary: primary, additional: [renamed])
    let old = try #require(choices.last)
    #expect(!updated.contains(old))
  }

  @Test func noDefaultPromptForMissingOrInactiveSource() {
    let contacts = RelayConfig(
      userEmail: "contacts@example.invalid", relayIMessages: false, relaySMS: false)
    #expect(GmailGuidePrompt.choices(primary: RelayConfig(), additional: []).isEmpty)
    #expect(GmailGuidePrompt.choices(primary: contacts, additional: []).isEmpty)
  }

  @Test(arguments: ["", "   ", "private@example.invalid", "Test\nNew line", "Label”", "a\u{202E}b"])
  func unsafeLabelsNeverEnterTheCopiedPrompt(_ label: String) throws {
    let config = RelayConfig(userEmail: "fixture@example.invalid", rootLabel: label)
    let item = try #require(GmailGuidePrompt.choices(primary: config, additional: []).first)
    #expect(item.text == nil)
  }
}
