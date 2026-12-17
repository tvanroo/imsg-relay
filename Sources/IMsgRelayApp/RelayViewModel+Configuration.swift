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

/// Only an attempted start with no permitted sources can be resumed by a settings edit.
/// The caller supplies the primary configuration after applying the current route rules.
struct PrimarySourceWait {
  private(set) var pending = false

  private func hasSource(_ delivery: RelayConfig) -> Bool {
    delivery.relayIMessages || delivery.relaySMS || delivery.enableContactEnrichmentSync
  }

  mutating func check(_ delivery: RelayConfig) -> Bool {
    pending = !hasSource(delivery)
    return !pending
  }

  func shouldRetry(_ delivery: RelayConfig, signedIn: Bool, authenticating: Bool, paused: Bool)
    -> Bool
  {
    pending && signedIn && !authenticating && !paused && hasSource(delivery)
  }

  mutating func cancel() { pending = false }
}

extension RelayViewModel {
  // Capture the original primary IDs before saving any routing edits. If the
  // inventory is locked, allow unrelated accounts to run and retry on save.
  func prepareInventoryUpgrade() throws {
    guard let initial = pendingInventoryBinding else { return }
    try SourcesInventoryStore.prepareLegacyMigration(config: initial)
    pendingInventoryBinding = nil
    inventoryUpgrade = Task.detached(priority: .utility) {
      try SourcesInventoryStore.migrateLegacyIfNeeded(config: initial)
    }
  }

  func saveVoicemailLabel(_ label: String) -> Bool {
    var updated = config
    updated.voicemailLabel = label
    guard configReadable, updated.voicemailLabelIssue == nil else { return false }
    do {
      try configStore.save(updated)
      config = updated
      return true
    } catch {
      return false
    }
  }

  func saveConfig() {
    guard configReadable else { return }
    do {
      try configStore.save(config)
      if let relayService {
        let updated = config
        Task {
          guard self.config == updated else { return }
          await relayService.updateConfig(self.primaryDeliveryConfig)
        }
      } else if primarySourceWait.pending {
        let generation = primaryGeneration
        Task {
          // Re-evaluate the latest filters and route policy after rapid edits.
          guard generation == primaryGeneration,
            primarySourceWait.shouldRetry(
              primaryDeliveryConfig, signedIn: isSignedIn, authenticating: isAuthenticating,
              paused: isPaused)
          else { return }
          await startRelayIfPossible()
        }
      }
      appendEvent(.info, "Messages relay settings saved")
    } catch {
      isPaused = true
      UserDefaults.standard.set(true, forKey: primaryPauseKey)
      Task { await stopRelay() }
      lastError =
        "Saving failed. The primary relay has paused. Check storage and save again before resuming."
    }
  }

  func googleRelaySwitchChanged() {
    guard multiConfigReadable else {
      multiConfig.messagesGmailEnabled = false
      lastError = "Restore the settings file and reopen Mac Relay to turn on Google accounts."
      return
    }
    do {
      try persistMultiConfig(multiConfig)
    } catch {
      multiConfig.messagesGmailEnabled = false
      lastError =
        "Google routes stopped. Settings could not be saved. Check storage before restarting Mac Relay."
    }
    changingGoogleSwitch = true
    Task {
      defer { changingGoogleSwitch = false }
      if multiConfig.messagesGmailEnabled {
        await refreshAdditionalAccounts()
        if isSignedIn { await startRelayIfPossible() }
      } else {
        await stopAdditionalAccounts()
        await stopRelay()
      }
    }
  }

  private func persistMultiConfig(_ updated: MultiRelayConfig) throws {
    guard let savedAssistantLibrary else {
      throw DestinationError.invalidConfiguration("Reopen Mac Relay to review your connections.")
    }
    try multiConfigStore.save(updated, checking: savedAssistantLibrary)
    self.savedAssistantLibrary = updated.assistantLibraryState
  }

  @discardableResult
  func setAssistantLibrary(
    _ selection: AssistantLibrarySelection, confirmed: DestinationConfig? = nil
  ) -> Bool {
    guard multiConfigReadable else { return false }
    var updated = multiConfig
    updated.assistantLibrary = selection
    if case .immich = selection {
      guard let confirmed, updated.assistantImmichDestination == confirmed else {
        lastError = "This connection changed. Review the library and try again."
        return false
      }
    }
    do {
      try persistMultiConfig(updated)
      multiConfig = updated
      return true
    } catch {
      lastError = error.localizedDescription
      return false
    }
  }

  func saveArchiveRoutes(_ draft: MultiRelayConfig) -> Bool {
    var updated = multiConfig
    guard multiConfigReadable, !isRunningPhotosTask, livePhotoTransfers == 0,
      !isRunningAdditionalSources,
      !changingGoogleSwitch, !googleBusy, !isAuthenticating, !isSyncingContacts,
      !isRunningSmokeTest,
      updated.mergeArchiveRoutes(from: draft)
    else {
      lastError = "A connection changed or is busy. Reopen archive flows and try again."
      return false
    }
    do {
      let previous = multiConfig
      try prepareInventoryUpgrade()
      try persistMultiConfig(updated)
      multiConfig = updated
      refreshSavedPipelines(
        catchUpPhotos: updated.photoCatchUpIDs(
          after: previous, manuallyPaused: photosBackupPaused))
      if previous.routePolicy != updated.routePolicy {
        changingGoogleSwitch = true
        primaryGeneration = UUID()
        Task {
          defer { changingGoogleSwitch = false }
          await stopAdditionalAccounts()
          await stopRelay()
          if multiConfig.messagesGmailEnabled {
            await refreshAdditionalAccounts()
            if isSignedIn {
              await startRelayIfPossible()
              await checkAndResumeBackfillIfNeeded()
            }
          }
        }
      }
      return true
    } catch {
      lastError = error.localizedDescription
      return false
    }
  }

  @discardableResult
  func saveMultiConfig() -> Bool {
    guard multiConfigReadable else { return false }
    do {
      var previous = try multiConfigStore.load()
      previous.pinAssistantLibrary()
      let routingChanged =
        previous.destinations != multiConfig.destinations
        || previous.routePolicy != multiConfig.routePolicy
        || ArchiveSource.allCases.contains {
          previous.primaryID(for: $0) != multiConfig.primaryID(for: $0)
            || previous.secondaryIDs(for: $0) != multiConfig.secondaryIDs(for: $0)
            || previous.isEnabled($0) != multiConfig.isEnabled($0)
        }
      if routingChanged
        && (isRunningPhotosTask || livePhotoTransfers > 0 || isRunningAdditionalSources)
      {
        multiConfig = previous
        lastError = "Wait for the current transfer to finish before changing storage routes."
        return false
      }
      do {
        if routingChanged { try prepareInventoryUpgrade() }
        try persistMultiConfig(multiConfig)
      } catch {
        multiConfig = previous
        throw error
      }
      appendEvent(.info, "Mac Relay configuration saved")
      refreshSavedPipelines(
        catchUpPhotos: multiConfig.photoCatchUpIDs(
          after: previous, manuallyPaused: photosBackupPaused))
      return true
    } catch {
      lastError = error.localizedDescription
      return false
    }
  }

  func updateThrottleConfig(_ newThrottle: RelayThrottleConfig) {
    multiConfig.throttle = newThrottle
    saveMultiConfig()
    if let pipe = photosPipeline {
      Task {
        await pipe.updateThrottleConfig(newThrottle)
      }
    }
  }
}
