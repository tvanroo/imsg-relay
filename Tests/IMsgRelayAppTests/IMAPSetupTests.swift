import IMsgRelayCore
import Testing

@testable import IMsgRelayApp

struct IMAPSetupTests {
  private var fixture: GoogleDestination {
    var destination = GoogleDestination()
    destination.config.gmailTransport = .imapAppPassword
    destination.config.relayIMessages = true
    destination.config.userEmail = "unit@example.invalid"
    return destination
  }

  @Test func newAccountsStartWithAllMessagesAndStayOffUntilEnabled() throws {
    var account = GoogleDestination()
    account.config.beginMessageSetup()
    #expect(!account.isEnabled)
    #expect(account.config.relayIMessages && account.config.relaySMS)
    #expect(!account.config.hasChatFilters && !account.config.needsChatSelection)
    #expect(!account.requiresGoogleOAuth && !account.hasContacts)
    account.config.userEmail = "unit@example.invalid"
    account.isEnabled = true
    try GoogleDestinationsStore.validate([account], primaryEmail: "")
    account.config.excludedChatIdentifiers = ["exclude"]
    #expect(account.config.hasChatFilters)
    account.config.filterMode = .allowlist
    #expect(account.config.needsChatSelection)
    #expect(throws: GoogleDestinationError.missingAllowlist) {
      try GoogleDestinationsStore.validate([account], primaryEmail: "")
    }
    account.config.includedChatIdentifiers = ["include"]
    #expect(!account.config.needsChatSelection)
    try GoogleDestinationsStore.validate([account], primaryEmail: "")
  }

  @Test func googlePasteAndPrerequisites() {
    var destination = fixture
    for raw in ["abcd efgh ijkl mnop\r\n", "abcd\u{00a0}efgh\u{200b}ijkl\u{202f}mnop\u{feff}"] {
      #expect(IMAPGmailClient.normalizeAppPassword(raw) == "abcdefghijklmnop")
      #expect(IMAPSetup.issue(account: destination, password: raw, saved: false) == nil)
    }
    #expect(IMAPSetup.issue(account: destination, password: "abc", saved: true) != nil)
    #expect(IMAPSetup.issue(account: destination, password: "", saved: true) == nil)
    #expect(IMAPSetup.issue(account: destination, password: "", saved: false) != nil)
    #expect(!destination.requiresGoogleOAuth)
    destination.config.enableContactEnrichmentSync = true
    #expect(destination.requiresGoogleOAuth && destination.usesIMAPForMessages)
    destination.config.imapHost = "mail.example.invalid"
    #expect(!destination.matchesIMAPServer(of: fixture))
    #expect(IMAPSetup.issue(account: destination, password: "abc", saved: false) == nil)
    destination.config.imapPort = 70000
    #expect(IMAPSetup.issue(account: destination, password: "abc", saved: false) != nil)
  }

  @Test func rejectDifferentEndpointForSavedPassword() {
    let original = fixture
    var edited = original
    #expect(edited.matchesIMAPServer(of: original))
    edited.config.imapPort = 143
    #expect(!edited.matchesIMAPServer(of: original))
    edited = original
    edited.config.imapHost = "custom.invalid"
    #expect(!edited.matchesIMAPServer(of: original))
    edited = original
    edited.config.userEmail = "another@example.invalid"
    #expect(!edited.matchesIMAPServer(of: original))
  }

  @Test func recoveryUsesSelectedTypeAndServerWithoutEchoingReplies() {
    var account = fixture
    for reason in ["AUTHENTICATIONFAILED", "IMAP access is disabled", "Invalid credentials"] {
      let failure = IMAPRelayError.authenticationFailed(reason + " PRIVATE_MARKER")
      account.config.imapHost = "imap.gmail.com"
      account.config.accountType = .personal
      let personal = IMAPSetup.recovery(failure, for: account)
      #expect(personal.contains("Gmail"))
      #expect(!personal.contains("Workspace") && !personal.contains("admin"))
      if reason == "AUTHENTICATIONFAILED" {
        #expect(personal.contains("16-character") && personal.contains("address"))
      }
      account.config.accountType = .workspace
      let managed = IMAPSetup.recovery(failure, for: account)
      #expect(managed.contains("Workspace administrator"))
      account.config.imapHost = "custom.invalid"
      let custom = IMAPSetup.recovery(failure, for: account)
      #expect(
        !custom.contains("Google") && !custom.contains("Workspace") && !custom.contains("Gmail"))
      for message in [personal, managed, custom, failure.localizedDescription] {
        #expect(!message.contains("PRIVATE_MARKER"))
        #expect(!message.contains(account.config.userEmail))
      }
    }
  }

  @Test func browserChallengeAndTimeoutKeepTheirSpecificRecovery() {
    var account = fixture
    for kind in GoogleAccountType.allCases {
      account.config.accountType = kind
      let challenge = IMAPRelayError.authenticationFailed("WEBLOGINREQUIRED PRIVATE_MARKER")
      let text = IMAPSetup.recovery(challenge, for: account)
      #expect(text.contains("browser") && !text.contains("PRIVATE_MARKER"))
      #expect(IMAPSetup.recovery(IMAPRelayError.timeout, for: account).contains("timed out"))
    }
  }
}
