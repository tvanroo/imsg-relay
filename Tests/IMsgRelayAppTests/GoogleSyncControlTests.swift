import IMsgRelayCore
import RelayCore
import Testing

@testable import IMsgRelayApp

struct GoogleSyncControlTests {
  @Test func globalPauseExplainsEveryGoogleFlowIncludingIncomingContacts() {
    var config = MultiRelayConfig(messagesGmailEnabled: false)
    let primary = CopyEndpoint.google("primary")
    let extra = CopyEndpoint.google("extra")
    let routes =
      [primary, extra].flatMap { account in
        [CopyEndpoint.messages, .voicemail, .contacts].map { CopyRoute(from: $0, to: account) }
      } + [CopyRoute(from: primary, to: .contacts)]

    func issues(_ route: CopyRoute) -> [String] {
      config.googleIssues(for: route, enabled: true, connected: true, settings: RelayConfig())
    }
    #expect(GoogleSync.recovery.contains(GoogleSync.title))
    for route in routes {
      #expect(issues(route) == [GoogleSync.recovery])
    }
    config.messagesGmailEnabled = true
    for route in routes {
      #expect(issues(route).isEmpty)
    }
  }

  @Test func resumingGooglePreservesSeparateBlockersAndIndependentVoicemail() {
    let primary = CopyEndpoint.google("primary")
    let messages = CopyRoute(from: .messages, to: primary)
    let voicemail = CopyRoute(from: .voicemail, to: primary)
    let extra = CopyRoute(from: .voicemail, to: .google("extra"))
    var config = MultiRelayConfig(messagesGmailEnabled: false)
    config.routePolicy.paused.insert(messages)
    config.routePolicy.destinationRefusals.insert(extra)

    func status(_ route: CopyRoute) -> String? {
      let issues = config.googleIssues(
        for: route, enabled: true, connected: true, settings: RelayConfig())
      return config.routePolicy.restrictionStatus(for: route, issues: issues)
    }
    #expect(status(messages) == "Blocked")
    config.messagesGmailEnabled = true
    #expect(status(messages) == "Paused")
    #expect(status(extra) == "Blocked")
    #expect(
      config.googleIssues(for: voicemail, enabled: false, connected: true, settings: RelayConfig())
        .isEmpty)
    #expect(
      !config.googleIssues(for: extra, enabled: false, connected: true, settings: RelayConfig())
        .isEmpty)
  }

  @Test func accountBadgesSeparateGlobalPauseFromSignInAndIndividualChoices() {
    #expect(
      GoogleSync.accountBadge(connected: true, enabled: true, syncing: false)
        == GoogleSync.offBadge)
    #expect(GoogleSync.accountBadge(connected: true, enabled: true, syncing: true) == "Enabled")
    for syncing in [false, true] {
      #expect(GoogleSync.accountBadge(connected: true, enabled: false, syncing: syncing) == "Off")
      #expect(
        GoogleSync.accountBadge(connected: false, enabled: true, syncing: syncing)
          == "Sign in required")
    }
  }

  @Test func explainsScopeAndCatchUpBeforeResuming() {
    for enabled in [false, true] {
      let detail = GoogleSync.detail(enabled: enabled)
      for source in ["Messages", "voicemail", "Contacts"] {
        #expect(detail.contains(source))
      }
    }
    let resume = GoogleSync.detail(enabled: false)
    #expect(resume.contains("missed messages"))
    #expect(resume.contains("current filters"))
    #expect(resume.contains("Paused flows stay paused"))
  }
}
