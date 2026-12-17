import IMsgRelayCore
import RelayCore
import Testing

@testable import IMsgRelayApp

struct PrimarySourceWaitTests {
  private var off: RelayConfig {
    var config = RelayConfig()
    config.setMessagesEnabled(false)
    config.enableContactEnrichmentSync = false
    return config
  }

  @Test func finalSourceSwitchCanRestartWithoutAnExistingService() {
    var wait = PrimarySourceWait()
    var settings = off
    var routes = MultiRelayConfig()
    let path = CopyRoute(from: .messages, to: .google("primary"))
    routes.routePolicy.paused.insert(path)
    routes.routePolicy.destinationRefusals.insert(path)
    func effective() -> RelayConfig { settings.limitedByRoutes(routes, accountID: "primary") }
    func retry() -> Bool {
      wait.shouldRetry(effective(), signedIn: true, authenticating: false, paused: false)
    }

    let canStart = wait.check(effective())
    #expect(!canStart)
    routes.routePolicy.paused.remove(path)
    settings.setMessagesEnabled(true)
    #expect(!retry())
    routes.routePolicy.destinationRefusals.remove(path)
    routes.messagesGmailEnabled = false
    #expect(!retry())
    routes.messagesGmailEnabled = true
    #expect(retry())
    let resumed = wait.check(effective())
    #expect(resumed)
    #expect(!retry())
  }

  @Test func filterEditsKeepTheLatestSelectionAndNeverStartAStoppedService() {
    var wait = PrimarySourceWait()
    var settings = off
    let canStart = wait.check(settings)
    #expect(!canStart)
    settings.excludedChatIdentifiers = ["synthetic"]
    func retry() -> Bool {
      wait.shouldRetry(settings, signedIn: true, authenticating: false, paused: false)
    }
    #expect(!retry())
    settings.setMessagesEnabled(true)
    settings.excludedChatIdentifiers = ["new selection"]
    #expect(retry())
    settings.setMessagesEnabled(false)
    #expect(!retry())
    settings.setMessagesEnabled(true)
    wait.cancel()
    #expect(!retry())
    settings.excludedChatIdentifiers = []
    #expect(!retry())
  }

  @Test func manualPauseAndAuthenticationPreventAutomaticStart() {
    var wait = PrimarySourceWait()
    var settings = off
    let canStart = wait.check(settings)
    #expect(!canStart)
    settings.setMessagesEnabled(true)
    #expect(!wait.shouldRetry(settings, signedIn: true, authenticating: false, paused: true))
    #expect(!wait.shouldRetry(settings, signedIn: false, authenticating: false, paused: false))
    #expect(!wait.shouldRetry(settings, signedIn: true, authenticating: true, paused: false))
    #expect(wait.shouldRetry(settings, signedIn: true, authenticating: false, paused: false))
  }

  @Test func contactsCanStartIndependentlyWhileMessagesRemainBlocked() {
    var wait = PrimarySourceWait()
    var settings = off
    settings.setMessagesEnabled(true)
    var routes = MultiRelayConfig()
    routes.routePolicy.paused.insert(CopyRoute(from: .messages, to: .google("primary")))
    routes.routePolicy.paused.insert(CopyRoute(from: .contacts, to: .google("extra")))
    func effective() -> RelayConfig { settings.limitedByRoutes(routes, accountID: "primary") }
    let canStart = wait.check(effective())
    #expect(!canStart)
    settings.enableContactEnrichmentSync = true
    #expect(wait.shouldRetry(effective(), signedIn: true, authenticating: false, paused: false))
    #expect(!effective().relayIMessages && !effective().relaySMS)
    #expect(effective().enableContactEnrichmentSync)
  }
}
