import Foundation
import IMsgCore
import IMsgRelayCore
import SwiftUI

extension RelayViewModel {
  func googleClient(for account: GoogleDestination, secrets: any SecretStoring = KeychainStore())
    -> GoogleOAuthClient
  {
    GoogleOAuthClient(
      namespace: account.keychainService, expectedEmail: account.config.userEmail,
      messages: (account.hasMessages || account.hasVoicemail) && !account.usesIMAPForMessages,
      contacts: account.hasContacts,
      usePrimaryClientSecret: account.reusePrimaryClient, primaryClientID: config.oauthClientID,
      secretStore: secrets)
  }

  private func imapCredentialStore(for account: GoogleDestination) -> IMAPCredentialStore {
    IMAPCredentialStore(namespace: account.keychainService)
  }

  private func imapClient(for account: GoogleDestination) -> IMAPGmailClient {
    IMAPGmailClient(
      host: account.config.imapHost,
      port: account.config.imapPort,
      email: account.config.userEmail,
      credentialStore: imapCredentialStore(for: account),
      markAsRead: account.config.markAsRead
    )
  }

  private func isAccountAuthenticated(_ account: GoogleDestination) async -> Bool {
    if account.usesIMAPForMessages && !imapCredentialStore(for: account).hasAppPassword() {
      return false
    }
    if account.requiresGoogleOAuth {
      return await googleClient(for: account).isSignedIn(clientID: account.config.oauthClientID)
    }
    return account.usesIMAPForMessages
  }

  func hasSavedIMAPPassword(for account: GoogleDestination) -> Bool {
    imapCredentialStore(for: account).hasAppPassword()
  }

  /// A user-initiated connection check never persists credentials or starts delivery.
  func checkIMAP(_ account: GoogleDestination, password: String) async throws {
    let saved = googleDestinations.contains { account.matchesIMAPServer(of: $0) }
    guard account.usesIMAPForMessages,
      IMAPSetup.issue(account: account, password: password, saved: saved) == nil
    else { throw IMAPRelayError.missingCredentials }
    try await imapClient(for: account).testConnection(overridePassword: password)
  }

  func loadAdditionalAccounts() async {
    do {
      googleDestinations = try GoogleDestinationsStore().load()
      googleStoreAvailable = true
      await refreshAdditionalAccounts()
    } catch {
      googleError =
        "Could not read saved Google accounts. Existing settings were left intact. \(error.localizedDescription)"
    }
  }

  func refreshAdditionalAccounts() async {
    guard !googleBusy, !googleStopping else { return }
    googleBusy = true
    defer { googleBusy = false }
    for account in googleDestinations where googleServices[account.id] == nil {
      await startAdditionalAccount(account)
    }
  }

  private func pauseBeforeChanging(_ account: GoogleDestination) async throws {
    let key = "GooglePausePending." + account.id.uuidString
    UserDefaults.standard.set(true, forKey: key)
    await stopAdditionalAccount(account.id)
    var paused = account
    paused.isEnabled = false
    do {
      try persistGoogle(googleDestinations.map { $0.id == account.id ? paused : $0 })
      UserDefaults.standard.removeObject(forKey: key)
    } catch {
      googleStatuses[account.id] =
        "Paused. Could not save settings. Retry turning off before restarting."
      throw GoogleSettingsError.pauseFailed
    }
  }

  private func startAdditionalAccount(_ account: GoogleDestination) async {
    let id = account.id
    guard !UserDefaults.standard.bool(forKey: "GooglePausePending." + id.uuidString) else {
      googleStatuses[id] = "Paused. Retry turning off to save settings."
      return
    }
    let generation = UUID()
    googleGenerations[id] = generation
    let auth = googleClient(for: account)
    guard await isAccountAuthenticated(account) else {
      googleConnected.remove(id)
      googleStatuses[id] =
        account.usesIMAPForMessages && !account.requiresGoogleOAuth
        ? "Enter your IMAP App Password." : "Reconnect this account."
      return
    }
    googleConnected.insert(id)
    guard account.isEnabled, multiConfig.messagesGmailEnabled, !googleStopping,
      googleGenerations[id] == generation
    else {
      googleStatuses[id] = "Off"
      return
    }
    // Use a narrowed copy only. Preserve the saved selection and checkpoint so clearing
    // the last restriction catches up using the user's current filters.
    let effective = account.config.limitedByRoutes(multiConfig, accountID: id.uuidString)
    let needsMessages = effective.relayIMessages || effective.relaySMS
    guard account.hasMessages || account.hasContacts else {
      googleStatuses[id] =
        VoicemailGmailController.shared.selection(for: account).hasVoicemail
        ? nil : "Edit this account to choose a source."
      return
    }
    guard needsMessages || effective.enableContactEnrichmentSync else {
      googleStatuses[id] = "Messages and contact delivery paused. Review route permissions."
      return
    }
    do {
      let messages = try MessageStore(path: config.messagesDBPath ?? MessageStore.defaultPath)
      let ledger = try RelayStore(path: account.stateDatabase.path)
      if needsMessages, try ledger.lastProcessedRowID() == nil {
        // Never infer consent to historical delivery from a missing state file.
        try ledger.setLastProcessedRowID(messages.maxRowID())
      }
      let gmailTransportClient: any GmailAPIClient =
        account.usesIMAPForMessages ? imapClient(for: account) : LiveGmailClient(oauth: auth)
      let service = RelayService(
        messageStore: messages, relayStore: ledger, gmailClient: gmailTransportClient,
        peopleClient: LivePeopleClient(oauth: auth),
        contactsDirectory: account.deliveryDirectory(
          contactsDirectory, policy: multiConfig.routePolicy),
        config: effective
      ) { [weak self] event in
        Task { @MainActor in
          guard let self, self.googleGenerations[id] == generation else { return }
          switch event.level {
          case .error, .warning:
            self.googleStatuses[id] =
              event.summary.contains("Ambiguous chat")
              ? "Skipped a chat that matches more than one conversation. Review selected chats."
              : "Delivery needs attention. Check Google access and reconnect if needed."
          case .relayed:
            self.googleStatuses[id] =
              "Last delivery \(event.timestamp.formatted(date: .abbreviated, time: .shortened))"
          default: break
          }
        }
      }
      googleServices[id] = service
      googleStatuses[id] = "Active"
      await service.start()
      if googleGenerations[id] != generation { await service.stop() }
    } catch {
      googleStatuses[id] = "Can't open Messages or delivery history. Check Full Disk Access."
    }
  }

  private func stopAdditionalAccount(_ id: UUID) async {
    googleGenerations[id] = nil
    let service = googleServices.removeValue(forKey: id)
    googleStatuses[id] = "Off"
    await service?.stop()
  }

  func stopAdditionalAccounts() async {
    googleGenerations.removeAll()
    let running = googleServices
    googleServices.removeAll()
    for (id, service) in running {
      googleStatuses[id] = "Off"
      await service.stop()
    }
  }

  private func persistGoogle(_ next: [GoogleDestination]) throws {
    let store = GoogleDestinationsStore()
    guard googleStoreAvailable, try store.load() == googleDestinations else {
      throw GoogleSettingsError.reload
    }
    try store.save(next)
    googleDestinations = next
  }

  func saveGoogleDestination(
    _ draft: GoogleDestination, secret: String, imapAppPassword: String = "", authorize: Bool
  ) async -> Bool {
    guard !googleBusy, !isAuthenticating, !googleStopping, googleStoreAvailable else {
      googleError = "Account settings are unavailable. Try reopening Mac Relay."
      return false
    }
    googleBusy = true
    googleError = nil
    defer { googleBusy = false }
    let id = draft.id
    let old = googleDestinations.first { $0.id == id }
    var account = draft
    account.config.userEmail = draft.config.userEmail.trimmingCharacters(
      in: .whitespacesAndNewlines)
    account.config.oauthClientID = (draft.reusePrimaryClient ? config : draft.config)
      .oauthClientID.trimmingCharacters(in: .whitespacesAndNewlines)
    account.config.imapHost = draft.config.imapHost.trimmingCharacters(in: .whitespacesAndNewlines)
    if account.config.imapHost.isEmpty {
      account.config.imapHost = IMAPGmailClient.defaultGmailHost
    }
    account.config.restrictToSelectedServices = true
    let previous = old.map { VoicemailGmailController.shared.selection(for: $0) }
    if let issue = account.voicemailEditIssue(previousSelection: previous) {
      googleError = issue
      return false
    }
    let others = googleDestinations.filter { $0.id != id }
    do {
      if let old, old.keychainService != account.keychainService {
        throw GoogleSettingsError.identity
      }
      account.isEnabled = true
      try GoogleDestinationsStore.validate(others + [account], primaryEmail: config.userEmail)
      account.preserveActivation(from: old)
      let oauthEdits = GoogleAccountEdits(KeychainStore())
      let imapEdits = GoogleAccountEdits(KeychainStore(service: account.keychainService))
      let auth = googleClient(for: account, secrets: oauthEdits)
      if account.usesIMAPForMessages, let old, !account.matchesIMAPServer(of: old),
        IMAPGmailClient.normalizeAppPassword(imapAppPassword).isEmpty
      {
        throw IMAPRelayError.missingCredentials
      }
      if account.usesIMAPForMessages {
        let store = IMAPCredentialStore(secretStore: imapEdits)
        let cleanedPassword = IMAPGmailClient.normalizeAppPassword(imapAppPassword)
        if !cleanedPassword.isEmpty {
          try await imapClient(for: account).testConnection(overridePassword: cleanedPassword)
          try store.saveAppPassword(cleanedPassword)
        } else if authorize || !store.hasAppPassword() {
          guard store.hasAppPassword() else {
            throw IMAPRelayError.missingCredentials
          }
          try await imapClient(for: account).testConnection()
        }
      }

      if account.requiresGoogleOAuth {
        let alreadySignedIn = await auth.isSignedIn(clientID: account.config.oauthClientID)
        let oauthNeeded =
          authorize || old == nil || old?.config.oauthClientID != account.config.oauthClientID
          || old?.reusePrimaryClient != account.reusePrimaryClient
          || old?.usesIMAPForMessages != account.usesIMAPForMessages
          || old?.hasContacts != account.hasContacts
          || !alreadySignedIn
        if oauthNeeded {
          _ = try await auth.authorizeInteractive(
            clientID: account.config.oauthClientID,
            clientSecret: account.reusePrimaryClient || secret.isEmpty ? nil : secret)
        }
      }

      try Task.checkCancellation()
      guard !googleStopping, googleDestinations.first(where: { $0.id == id }) == old else {
        throw GoogleSettingsError.reload
      }
      var next = googleDestinations
      if let i = next.firstIndex(where: { $0.id == id }) {
        next[i] = account
      } else {
        next.append(account)
      }
      // Pause only the worker while swapping the policy. A failed edit must never
      // write a disabled account or run the proposed policy.
      if old?.isEnabled == true { await stopAdditionalAccount(id) }
      do {
        try Task.checkCancellation()
        try oauthEdits.commit {
          try imapEdits.commit { try persistGoogle(next) }
        }
      } catch {
        if let old, old.isEnabled { await startAdditionalAccount(old) }
        throw error
      }
      let voicemail = VoicemailGmailController.shared
      if let old, old.hasVoicemail && !account.hasVoicemail {
        try await voicemail.remove(account: old)
      }
      googleConnected.insert(id)
      if account.isEnabled {
        await startAdditionalAccount(account)
        voicemail.activate(account, vm: self)
      } else {
        googleStatuses[id] = "Off"
      }
      return true
    } catch {
      googleError = IMAPSetup.recovery(error, for: account)
      return false
    }
  }

  func setGoogleEnabled(_ account: GoogleDestination, enabled: Bool) async {
    guard !googleBusy, !isAuthenticating, !googleStopping, googleDestinations.contains(account),
      account.isEnabled != enabled
    else { return }
    googleBusy = true
    googleError = nil
    defer { googleBusy = false }
    do {
      guard enabled else {
        try await pauseBeforeChanging(account)
        return
      }
      var updated = account
      updated.isEnabled = true
      guard multiConfig.messagesGmailEnabled else { throw GoogleSettingsError.globalOff }
      guard await isAccountAuthenticated(updated)
      else {
        googleConnected.remove(account.id)
        throw GoogleSettingsError.reconnect
      }
      // Only create the first checkpoint after the explicit activation is durable.
      try persistGoogle(googleDestinations.map { $0.id == updated.id ? updated : $0 })
      await startAdditionalAccount(updated)
      VoicemailGmailController.shared.activate(updated, vm: self)
    } catch {
      googleError = error.localizedDescription
    }
  }

  func removeGoogleDestination(_ account: GoogleDestination) async {
    guard !googleBusy, !isAuthenticating, googleDestinations.contains(account) else { return }
    googleBusy = true
    googleError = nil
    defer { googleBusy = false }
    do {
      // Keep a disabled row if local Keychain cleanup fails, so removal can be retried.
      try await pauseBeforeChanging(account)
      try await VoicemailGmailController.shared.remove(account: account)
      try await googleClient(for: account).removeDestinationCredentials()
      imapCredentialStore(for: account).deleteAppPassword()
      googleConnected.remove(account.id)
      try persistGoogle(googleDestinations.filter { $0.id != account.id })
      googleStatuses[account.id] = nil
    } catch { googleError = error.localizedDescription }
  }
}

private enum GoogleSettingsError: LocalizedError {
  case identity, reconnect, reload, globalOff, pauseFailed
  var errorDescription: String? {
    switch self {
    case .pauseFailed:
      "Delivery stopped, but the change could not be saved. Retry before reopening Mac Relay."
    case .identity: "Add a separate account for a different email address."
    case .reconnect: "Sign in again to authorize these sources."
    case .reload: "Saved settings changed. Reopen Mac Relay before editing accounts."
    case .globalOff: "Turn on Messages Relay in Overview first."
    }
  }
}
