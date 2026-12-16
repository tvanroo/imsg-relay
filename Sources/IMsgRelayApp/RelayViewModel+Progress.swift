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
  func toggleRelayCardPause(id: String) {
    switch id {
    case "messages_gmail":
      togglePause()
    case "photos_archive":
      togglePhotosPause()
    case "voice_memos":
      multiConfig.additionalSources.voiceMemosEnabled.toggle()
      saveMultiConfig()
    case "apple_notes":
      multiConfig.additionalSources.notesEnabled.toggle()
      saveMultiConfig()
    case "contacts_snapshot":
      multiConfig.additionalSources.contactsSnapshotEnabled.toggle()
      saveMultiConfig()
    default:
      break
    }
  }

  func runRelayCardAction(id: String) {
    switch id {
    case "messages_gmail":
      if isBackfilling {
        cancelBackfill()
      } else {
        runBackfill()
      }
    case "photos_archive":
      if isRunningPhotosTask {
        cancelPhotosTask()
      } else {
        runPhotosBackfill()
      }
    case "voice_memos", "apple_notes", "contacts_snapshot":
      runAdditionalSourcesNow()
    default:
      break
    }
  }

  var relayProgressCards: [RelayCardSnapshot] {
    var cards: [RelayCardSnapshot] = []

    // 1. Messages -> Gmail card
    if multiConfig.messagesGmailEnabled {
      let msgState: PipelineState =
        if !fullDiskAccessGranted {
          .permissionDenied
        } else if !isSignedIn {
          .idle
        } else if isPaused {
          .paused
        } else if isBackfilling {
          .syncing
        } else if isRelayRunning {
          .running
        } else {
          .idle
        }

      let emailSummary =
        config.userEmail.isEmpty
        ? (isSignedIn ? "Gmail Signed In" : "Gmail Sign-In Required")
        : "Gmail · \(config.userEmail)"

      let msgProgressFraction: Double? = nil
      var msgProgressSummary = "Messages -> Gmail ready"
      if let bp = backfillProgress, isBackfilling {
        msgProgressSummary =
          "Backfill: \(bp.scannedMessages) scanned · \(bp.relayedEmails) emails (\(bp.currentChatName))"
      } else if let s = stats {
        msgProgressSummary =
          "\(s.totalRelayedMessages) messages · \(s.trackedThreads) threads · \(s.syncedContacts) contacts"
      } else {
        msgProgressSummary = statusMessage
      }

      cards.append(
        RelayCardSnapshot(
          id: "messages_gmail",
          title: googleDestinations.isEmpty ? "Messages → Gmail" : "Messages → Gmail · Primary",
          systemImage: "bubble.left.and.text.bubble.right",
          tint: .blue,
          destinationSummary: emailSummary,
          state: msgState,
          activeOperation: isBackfilling
            ? "Historical Backfill" : (isRelayRunning ? "Live Watcher" : nil),
          progressFraction: msgProgressFraction,
          progressSummary: msgProgressSummary,
          throughputSummary: config.dryRun ? "Dry-Run Mode" : nil,
          errorMessage: nil,
          isPaused: isPaused,
          isBusy: isBackfilling,
          editSection: .messagesGmail
        )
      )
    }

    if multiConfig.messagesGmailEnabled {
      for account in googleDestinations {
        let active = googleServices[account.id] != nil
        cards.append(
          RelayCardSnapshot(
            id: account.id.uuidString,
            title: account.name.isEmpty ? "Google account" : account.name,
            systemImage: "envelope", tint: .blue, destinationSummary: account.config.userEmail,
            state: active ? .running : (account.isEnabled ? .idle : .paused),
            activeOperation: nil, progressFraction: nil,
            progressSummary: googleStatuses[account.id] ?? "Checking",
            throughputSummary: nil, errorMessage: nil, isPaused: !account.isEnabled, isBusy: false,
            editSection: .messagesGmail))
      }
    }

    // 2. Apple Photos -> Archive card
    let primaryDest = selectedPrimaryDestinationConfig()
    if multiConfig.photos.enabled || primaryDest != nil || isRunningPhotosTask {
      let effectiveState: PipelineState =
        if isRunningPhotosTask {
          photosPipelineState == .idle || photosPipelineState == .running
            ? .syncing : photosPipelineState
        } else if photosBackupPaused {
          .paused
        } else if !photosAuthorization.canReadAssets {
          .permissionDenied
        } else if !multiConfig.photos.enabled {
          .idle
        } else {
          photosPipelineState == .idle && multiConfig.photos.liveWatchEnabled
            ? .running : photosPipelineState
        }

      let destTitle =
        primaryDest.map { "\($0.name) [\($0.kind.displayName)]" }
        ?? "No primary destination selected"

      let counts = photosCounts
      let verified = photosProgress?.verifiedCount ?? counts?.verifiedCount ?? 0
      let total = max(photosProgress?.totalBaseline ?? 0, counts?.totalBaseline ?? 0)
      let pending =
        photosProgress?.pendingCount
        ?? ((counts?.pendingCount ?? 0) + (counts?.discoveredCount ?? 0))

      let fraction: Double? = total > 0 ? min(1.0, Double(verified) / Double(total)) : nil
      let pctText = fraction.map { "\(Int(($0 * 100).rounded()))%" } ?? "—"
      let progressText =
        total > 0
        ? "\(verified) / \(total) verified (\(pctText)) · \(pending) pending"
        : (photosTaskMessage.isEmpty
          ? "Ready — capture baseline or run backfill" : photosTaskMessage)

      var throughputParts: [String] = []
      let isCheckingOnly = (photosProgress?.bytesTransferredInRun ?? 0) == 0
      if let ipm = photosProgress?.itemsPerMinute, ipm > 0 {
        if isCheckingOnly {
          throughputParts.append(String(format: "Checking %.0f/min", ipm))
        } else {
          throughputParts.append(String(format: "%.1f uploaded/min", ipm))
        }
      }
      if !isCheckingOnly, let bps = photosProgress?.bytesPerSecond, bps > 0 {
        throughputParts.append(String(format: "%.1f MB/s", bps / 1_048_576.0))
      }
      if !isCheckingOnly, let eta = photosProgress?.estimatedSecondsRemaining, eta > 1,
        isRunningPhotosTask
      {
        let mins = Int(eta / 60)
        let secs = Int(eta) % 60
        throughputParts.append(mins > 0 ? "ETA ~\(mins)m \(secs)s" : "ETA ~\(secs)s")
      }

      cards.append(
        RelayCardSnapshot(
          id: "photos_archive",
          title: "Apple Photos -> Archive",
          systemImage: primaryDest?.kind.systemImage ?? "photo.on.rectangle.angled",
          tint: primaryDest?.kind.tintColor ?? .indigo,
          destinationSummary: destTitle,
          state: effectiveState,
          activeOperation: photosBackupPaused
            ? photosPauseReason
            : photosProgress?.phase
              ?? (photosTaskMessage.isEmpty ? nil : photosTaskMessage),
          progressFraction: fraction,
          progressSummary: progressText,
          throughputSummary: throughputParts.isEmpty
            ? nil : throughputParts.joined(separator: " · "),
          errorMessage: photosErrorMessage,
          isPaused: effectiveState == .paused || isPhotosPaused,
          isBusy: isRunningPhotosTask,
          editSection: .photosArchive
        )
      )
    }

    // 3. Enabled Additional Sources
    let add = multiConfig.additionalSources
    if add.voiceMemosEnabled {
      let destName =
        multiConfig.activePrimary(for: .voiceMemos)?.name ?? "Select destination"
      let vCount = additionalSourcesVerifiedCounts[.voiceMemos] ?? 0
      cards.append(
        RelayCardSnapshot(
          id: "voice_memos",
          title: "Voice Memos -> Archive",
          systemImage: "waveform",
          tint: .pink,
          destinationSummary: destName,
          state: isRunningAdditionalSources ? .syncing : .running,
          activeOperation: isRunningAdditionalSources ? "Archiving recordings..." : nil,
          progressFraction: nil,
          progressSummary: "\(vCount) recordings verified",
          throughputSummary: nil,
          errorMessage: nil,
          isPaused: false,
          isBusy: isRunningAdditionalSources,
          editSection: .additionalSources
        )
      )
    }

    if add.notesEnabled {
      let destName = multiConfig.activePrimary(for: .notes)?.name ?? "Select destination"
      let nCount = additionalSourcesVerifiedCounts[.appleNotes] ?? 0
      cards.append(
        RelayCardSnapshot(
          id: "apple_notes",
          title: "Apple Notes -> Markdown",
          systemImage: "note.text",
          tint: .yellow,
          destinationSummary: destName,
          state: isRunningAdditionalSources ? .syncing : .running,
          activeOperation: isRunningAdditionalSources ? "Exporting notes..." : nil,
          progressFraction: nil,
          progressSummary: "\(nCount) notes verified",
          throughputSummary: nil,
          errorMessage: nil,
          isPaused: false,
          isBusy: isRunningAdditionalSources,
          editSection: .additionalSources
        )
      )
    }

    if add.contactsSnapshotEnabled {
      let destName =
        multiConfig.activePrimary(for: .contacts)?.name ?? "Select destination"
      let cCount = additionalSourcesVerifiedCounts[.contactsSnapshot] ?? 0
      cards.append(
        RelayCardSnapshot(
          id: "contacts_snapshot",
          title: "Apple Contacts -> Snapshot",
          systemImage: "person.crop.rectangle.stack",
          tint: .mint,
          destinationSummary: destName,
          state: isRunningAdditionalSources ? .syncing : .running,
          activeOperation: isRunningAdditionalSources ? "Snapshotting contacts..." : nil,
          progressFraction: nil,
          progressSummary: "\(cCount) snapshots verified",
          throughputSummary: "Interval: every \(add.contactsSnapshotIntervalHours)h",
          errorMessage: nil,
          isPaused: false,
          isBusy: isRunningAdditionalSources,
          editSection: .additionalSources
        )
      )
    }

    return cards
  }
}
