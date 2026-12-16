import RelayCore
import Testing

@testable import IMsgRelayCore

@Test func routeLimitsNeverRewriteSelectionsOrOtherAccounts() {
  var account = RelayConfig()
  account.setMessagesEnabled(true)
  account.enableContactEnrichmentSync = true
  account.enableTwoWayContactSync = true
  var config = MultiRelayConfig(messagesGmailEnabled: true)
  let accountID = "primary"
  let route = CopyRoute(from: .messages, to: .google(accountID))
  config.routePolicy.sourceRefusals.insert(route)
  config.routePolicy.destinationRefusals.insert(route)
  config.routePolicy.readDisabled.insert(.google(accountID))
  let blocked = account.limitedByRoutes(config, accountID: accountID)
  #expect(!blocked.hasMessageSource)
  #expect(blocked.enableContactEnrichmentSync)
  #expect(!blocked.enableTwoWayContactSync)
  #expect(account.limitedByRoutes(config, accountID: "second").hasMessageSource)
  config.routePolicy.sourceRefusals.remove(route)
  #expect(!account.limitedByRoutes(config, accountID: accountID).hasMessageSource)
  config.routePolicy.destinationRefusals.remove(route)
  config.routePolicy.readDisabled.removeAll()
  #expect(account.limitedByRoutes(config, accountID: accountID) == account)
  config.messagesGmailEnabled = false
  let off = account.limitedByRoutes(config, accountID: accountID)
  #expect(!off.hasMessageSource && !off.enableContactEnrichmentSync && !off.enableTwoWayContactSync)
}
