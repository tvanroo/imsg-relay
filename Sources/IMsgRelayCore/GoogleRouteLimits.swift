import RelayCore

extension RelayConfig {
  /// Narrow a runtime copy. Account scope and per-account cursors survive a temporary block.
  public func limitedByRoutes(_ config: MultiRelayConfig, accountID: String) -> RelayConfig {
    var result = self
    let account = CopyEndpoint.google(accountID)
    let policy = config.routePolicy
    if !config.messagesGmailEnabled || !policy.permits(from: .messages, to: account) {
      result.setMessagesEnabled(false)
    }
    if !config.messagesGmailEnabled || !policy.permits(from: .contacts, to: account) {
      result.enableContactEnrichmentSync = false
    }
    result.enableTwoWayContactSync =
      result.enableContactEnrichmentSync
      && enableTwoWayContactSync && policy.permits(from: account, to: .contacts)
    return result
  }
}
