import AdditionalSourcesCore
import Foundation
import IMsgCore
import IMsgRelayCore
import PhotosRelayCore
import RelayCore
import SwiftUI

#if os(macOS)
  import AppKit
  import Photos
#endif

extension RelayViewModel {
  private var primaryContactDirectory: any ContactDirectoryProviding {
    if multiConfig.routePolicy.permits(from: .contacts, to: .google("primary")) {
      return contactsDirectory
    }
    return InMemoryContactsDirectory(cards: [])
  }

  var primaryDeliveryConfig: RelayConfig {
    config.limitedByRoutes(multiConfig, accountID: "primary")
  }

  func saveClientSecret() {
    let secret = clientSecretInput
    Task {
      do {
        try await oauth.saveClientSecret(secret)
        hasStoredClientSecret = await oauth.hasClientSecret()
        clientSecretInput = ""
        appendEvent(
          .info,
          hasStoredClientSecret ? "Client secret saved to Keychain" : "Client secret cleared"
        )
      } catch {
        lastError = error.localizedDescription
      }
    }
  }

  func signInWithGoogle() {
    guard configReadable, !isAuthenticating, !googleBusy else { return }
    saveConfig()
    guard !config.oauthClientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      lastError = "Enter your Google OAuth Client ID first."
      return
    }
    isAuthenticating = true
    lastError = nil
    let cid = config.oauthClientID
    let secret = clientSecretInput.isEmpty ? nil : clientSecretInput

    Task {
      defer { isAuthenticating = false }
      do {
        #if os(macOS)
          let (email, _) = try await oauth.authorizeInteractive(
            clientID: cid,
            clientSecret: secret,
            expectedEmail: config.userEmail.isEmpty ? nil : config.userEmail,
            excludedEmails: googleDestinations.map { $0.config.userEmail }
          )
          if !email.isEmpty {
            config.userEmail = email
          }
          clientSecretInput = ""
          saveConfig()
          await refreshStatus()
          appendEvent(.info, "Signed in to Google as \(config.userEmail)")
          await startRelayIfPossible()
        #endif
      } catch {
        lastError = error.localizedDescription
        appendEvent(.error, "Google sign-in failed: \(error.localizedDescription)")
      }
    }
  }

  func signOut() {
    guard !googleBusy, !isAuthenticating else { return }
    isAuthenticating = true
    Task {
      defer { isAuthenticating = false }
      await stopRelay()
      do {
        try await oauth.signOut()
        isSignedIn = false
        statusMessage = "Signed out"
        appendEvent(.info, "Signed out of Google")
      } catch {
        lastError = error.localizedDescription
      }
    }
  }

  func startRelayIfPossible() async {
    guard configReadable, multiConfigReadable, !isRelayRunning, !startingPrimary, !googleStopping,
      multiConfig.messagesGmailEnabled
    else { return }
    guard primarySourceWait.check(primaryDeliveryConfig) else {
      statusMessage = "No permitted flows"
      return
    }
    guard !isPaused else {
      statusMessage = "Paused"
      return
    }
    startingPrimary = true
    defer { startingPrimary = false }
    let generation = primaryGeneration
    guard await oauth.isSignedIn() else {
      statusMessage = "Sign in required"
      return
    }
    #if os(macOS)
      let granted = AppleContactsDirectory.isAuthorized
      contactsAuthorized = granted
      if granted {
        contactsDirectory.reload()
        indexedContactHandles = contactsDirectory.indexedHandleCount
      }
    #endif
    do {
      guard generation == primaryGeneration, multiConfig.messagesGmailEnabled, !isPaused,
        !googleStopping
      else { return }
      // The source may have been turned back off while checking sign-in.
      guard primarySourceWait.check(primaryDeliveryConfig) else {
        statusMessage = "No permitted flows"
        return
      }
      let dbPath = config.messagesDBPath ?? MessageStore.defaultPath
      let msgStore = try MessageStore(path: dbPath)
      let rStore = try RelayStore()
      let gmail = LiveGmailClient(oauth: oauth)
      let people = LivePeopleClient(oauth: oauth)

      let service = RelayService(
        messageStore: msgStore,
        relayStore: rStore,
        gmailClient: gmail,
        peopleClient: people,
        contactsDirectory: primaryContactDirectory,
        config: primaryDeliveryConfig,
        onEvent: { [weak self] event in
          Task { @MainActor in
            self?.appendEvent(event.level, event.summary)
            await self?.refreshStatsOnly()
          }
        }
      )
      self.relayService = service
      let msgPipe = MessagesGmailPipeline(
        relayService: service,
        statsProvider: { try? RelayStore().statsSnapshot() },
        serviceFactory: { service }
      )
      self.messagesPipeline = msgPipe
      if let supervisor {
        await supervisor.register(msgPipe)
      }
      guard generation == primaryGeneration, multiConfig.messagesGmailEnabled else { return }
      await service.start()
      guard generation == primaryGeneration else {
        await service.stop()
        return
      }
      isRelayRunning = true
      isPaused = false
      statusMessage = config.dryRun ? "Running (Dry-Run)" : "Active"
      lastError = nil
      await refreshPipelineSnapshots()
    } catch {
      lastError = error.localizedDescription
      statusMessage = "Error (check Full Disk Access)"
      appendEvent(.error, "Could not start Messages relay: \(error.localizedDescription)")
    }
  }

  func stopRelay() async {
    primarySourceWait.cancel()
    primaryGeneration = UUID()
    backfillTask?.cancel()
    let service = relayService
    relayService = nil
    messagesPipeline = nil
    await supervisor?.unregister(id: "messages_gmail")
    await service?.stop()
    isRelayRunning = false
    statusMessage = isPaused ? "Paused" : "Stopped"
  }

  func togglePause() {
    // A worker may already exist while its start is still awaiting registration.
    // A second Start click must not persist a pause for the next launch.
    guard multiConfig.messagesGmailEnabled, !startingPrimary else { return }
    guard let service = relayService else {
      isPaused = false
      UserDefaults.standard.set(false, forKey: primaryPauseKey)
      Task { await startRelayIfPossible() }
      return
    }
    let nextPaused = !isPaused
    isPaused = nextPaused
    UserDefaults.standard.set(nextPaused, forKey: primaryPauseKey)
    statusMessage = nextPaused ? "Paused" : (config.dryRun ? "Running (Dry-Run)" : "Active")
    Task {
      await service.setPaused(nextPaused)
      await refreshPipelineSnapshots()
    }
  }

  func runContactsSync(dryRun: Bool) {
    guard multiConfig.messagesGmailEnabled, isSignedIn,
      primaryDeliveryConfig.enableContactEnrichmentSync
    else {
      return
    }
    isSyncingContacts = true
    lastError = nil
    Task {
      defer { isSyncingContacts = false }
      do {
        #if os(macOS)
          guard AppleContactsDirectory.isAuthorized else {
            lastError = "Allow Contacts access in Connections to sync contacts."
            return
          }
        #endif
        let service = try await ensureServiceForOneOff()
        let report = try await service.runContactSync(dryRun: dryRun)
        contactSyncPreview = report
        await refreshStatsOnly()
      } catch {
        lastError = error.localizedDescription
        appendEvent(.error, "Contacts sync failed: \(error.localizedDescription)")
      }
    }
  }

  func runBackfill(sinceOverride: Date? = nil) {
    guard !isPaused, multiConfig.messagesGmailEnabled, isSignedIn, !isBackfilling,
      primaryDeliveryConfig.relayIMessages || primaryDeliveryConfig.relaySMS
    else { return }
    isBackfilling = true
    backfillProgress = nil
    lastError = nil
    let since = sinceOverride ?? backfillSinceDate
    backfillTask = Task(priority: .utility) { [weak self] in
      guard let self else { return }
      defer {
        self.isBackfilling = false
        self.backfillTask = nil
      }
      do {
        #if os(macOS)
          let granted = AppleContactsDirectory.isAuthorized
          self.contactsAuthorized = granted
          if granted {
            self.contactsDirectory.reload()
            self.indexedContactHandles = self.contactsDirectory.indexedHandleCount
          }
        #endif
        let service = try await self.ensureServiceForOneOff()
        let final = try await service.runBackfill(since: since) { [weak self] prog in
          Task { @MainActor in
            self?.backfillProgress = prog
          }
        }
        self.backfillProgress = final
        await self.refreshStatsOnly()
      } catch {
        self.lastError = error.localizedDescription
        self.appendEvent(.error, "Backfill failed: \(error.localizedDescription)")
      }
    }
  }

  func cancelBackfill() {
    backfillTask?.cancel()
    backfillTask = nil
    isBackfilling = false
    if let rStore = try? RelayStore() {
      try? rStore.clearActiveBackfillJob()
    }
    appendEvent(.info, "Backfill cancelled by user")
  }

  private func ensureServiceForOneOff() async throws -> RelayService {
    if let relayService {
      await relayService.updateConfig(primaryDeliveryConfig)
      return relayService
    }
    let dbPath = config.messagesDBPath ?? MessageStore.defaultPath
    let msgStore = try MessageStore(path: dbPath)
    let rStore = try RelayStore()
    return RelayService(
      messageStore: msgStore,
      relayStore: rStore,
      gmailClient: LiveGmailClient(oauth: oauth),
      peopleClient: LivePeopleClient(oauth: oauth),
      contactsDirectory: primaryContactDirectory,
      config: primaryDeliveryConfig,
      onEvent: { [weak self] event in
        Task { @MainActor in
          self?.appendEvent(event.level, event.summary)
        }
      }
    )
  }
}
