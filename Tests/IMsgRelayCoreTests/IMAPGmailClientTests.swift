import Foundation
import Testing

@testable import IMsgRelayCore

@Suite("IMAP Gmail Transport & Personal Account Validation Tests")
struct IMAPGmailClientTests {
  @Test("Normalizes 16-char Google App Passwords and quotes IMAP strings safely")
  func passwordNormalizationAndQuoting() {
    #expect(IMAPGmailClient.normalizeAppPassword("abcd efgh ijkl mnop\n") == "abcdefghijklmnop")
    #expect(IMAPGmailClient.quoteIMAPString("iMessage/SMS") == "\"iMessage/SMS\"")
    #expect(IMAPGmailClient.quoteIMAPString(#"a"b\c"#) == #""a\"b\\c""#)
  }

  @Test func mailboxNamesUseModifiedUTF7WithoutChangingLoginQuoting() {
    #expect(IMAPGmailClient.quotedMailbox("Voice & Mail") == #""Voice &- Mail""#)
    #expect(IMAPGmailClient.quotedMailbox("台北/日本語") == #""&U,BTFw-/&ZeVnLIqe-""#)
    #expect(IMAPGmailClient.quotedMailbox("Voicemail") == #""Voicemail""#)
    #expect(IMAPGmailClient.quoteIMAPString("A&B") == #""A&B""#)
  }

  @Test("Parses APPENDUID from Gmail IMAP APPEND OK responses")
  func appendUIDParsing() {
    let line = "A0003 OK [APPENDUID 623451234 98765] (Success)"
    #expect(IMAPGmailClient.parseAppendUID(from: line) == "98765")
    #expect(IMAPGmailClient.parseAppendUID(from: "A0003 OK Success") == nil)
  }

  @Test("Extracts RFC-2822 Date header into IMAP INTERNALDATE and normalizes CRLF")
  func internalDateAndCRLF() {
    let mime = Data(
      "From: Test <test@example.com>\nDate: Wed, 16 Dec 2026 11:30:00 -0800\nSubject: Hi\n\nHello\nWorld"
        .utf8
    )
    let formatted = IMAPGmailClient.formatIMAPInternalDate(from: mime)
    #expect(formatted == "16-Dec-2026 19:30:00 +0000")

    let crlf = IMAPGmailClient.ensureCRLF(mime)
    let crlfText = String(decoding: crlf, as: UTF8.self)
    #expect(crlfText.contains("Subject: Hi\r\n\r\nHello\r\nWorld"))
  }

  @Test("Personal IMAP messages-only account validates with zero OAuth client ID")
  func personalIMAPValidationWithoutOAuth() throws {
    var dest = GoogleDestination()
    dest.isEnabled = true
    dest.config.userEmail = "personal-test@gmail.com"
    dest.config.accountType = .personal
    dest.config.gmailTransport = .imapAppPassword
    dest.config.relayIMessages = true
    dest.config.enableContactEnrichmentSync = false
    dest.config.filterMode = .denylist
    dest.config.oauthClientID = ""

    #expect(dest.usesIMAPForMessages == true)
    #expect(dest.requiresGoogleOAuth == false)
    try GoogleDestinationsStore.validate([dest], primaryEmail: "primary@example.com")

    // Enabling Contacts enrichment requires non-restricted OAuth client ID.
    dest.config.enableContactEnrichmentSync = true
    #expect(dest.requiresGoogleOAuth == true)
    #expect(throws: GoogleDestinationError.missingClient) {
      try GoogleDestinationsStore.validate([dest], primaryEmail: "primary@example.com")
    }
  }
}
