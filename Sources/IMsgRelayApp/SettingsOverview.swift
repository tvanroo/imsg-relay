import AdditionalSourcesCore
import IMsgCore
import IMsgRelayCore
import PhotosRelayCore
import RelayCore
import RelayReadModel
import SwiftUI

// MARK: - Overview Dashboard

struct OverviewDashboardView: View {
  @ObservedObject var vm: RelayViewModel
  let edit: (RelayEditor) -> Void
  @State private var showThrottleSheet = false

  var body: some View {
    RelayPageContainer {
      RelayPageHeader(
        title: "Overview",
        subtitle:
          "Manage accounts in Connections. Open Flows to see who can read your data and where copies go."
      ) {
        if let last = vm.lastHealthCheckAt {
          RelayPill(
            text: "Checked \(last.formatted(.relative(presentation: .named)))",
            tint: .green,
            systemImage: "heart.fill"
          )
        }
      }

      if let mig = vm.migrationReport, mig.legacyConfigDetected || mig.legacyStateDBDetected {
        RelayCard(
          title: "Previous settings found",
          subtitle: "Your existing relay settings are available here.",
          systemImage: "checkmark.shield.fill",
          tint: .green
        ) {
          Text(
            "Mac Relay is using your existing Messages history and saved sign-in."
          )
          .font(.callout)
          .foregroundStyle(.secondary)
        }
      }

      RelayCard(
        title: "Mac permissions",
        subtitle: "Choose the access you need. Check each source separately in Connections.",
        systemImage: "hand.raised.fill",
        tint: .blue
      ) {
        VStack(spacing: 10) {
          PermissionRow(
            granted: vm.fullDiskAccessGranted,
            title: vm.fullDiskAccessGranted
              ? "Messages database is readable"
              : "Can’t read Messages. Check Full Disk Access.",
            secondaryLabel: vm.fullDiskAccessGranted ? nil : "Reveal App",
            secondaryAction: { vm.revealAppInFinder() },
            actionLabel: "Open Settings",
            action: { vm.openFullDiskAccessSettings() }
          )
          Divider()
          PermissionRow(
            granted: vm.contactsAuthorized,
            title:
              vm.contactsAuthorized
              ? "Apple Contacts: Authorized (\(vm.indexedContactHandles) handles indexed)"
              : "Apple Contacts: Permission required for contact names & snapshots",
            secondaryLabel: vm.contactsAuthorized ? nil : "Prompt Access",
            secondaryAction: { vm.requestContactsPermission() },
            actionLabel: "Open Settings",
            action: { vm.openContactsSettings() }
          )
          Divider()
          PermissionRow(
            granted: vm.photosAuthorization.canReadAssets,
            title: vm.photosAuthorization.canReadAssets
              ? "Apple Photos: Authorized (\(vm.photosAuthorization.rawValue))"
              : (vm.photosAuthorization == .notDetermined
                ? "Apple Photos: Click Prompt Access to register Mac Relay in System Settings"
                : "Apple Photos: \(vm.photosAuthorization.rawValue) — enable in System Settings -> Photos"),
            secondaryLabel: vm.photosAuthorization.canReadAssets ? nil : "Prompt Access",
            secondaryAction: { vm.requestPhotosPermission() },
            actionLabel: "Open Settings",
            action: { vm.openPhotosSettings() }
          )
          Divider()
          PermissionRow(
            granted: vm.localNetworkStatus == .granted,
            title: localNetworkPermissionTitle,
            secondaryLabel: vm.localNetworkStatus == .granted ? nil : "Prompt / Check LAN",
            secondaryAction: { vm.requestLocalNetworkPermission() },
            actionLabel: "Open Settings",
            action: { vm.openLocalNetworkSettings() }
          )
        }

        Divider().padding(.vertical, 2)

        HStack(spacing: 10) {
          Button("Recheck access") {
            Task { await vm.recheckPermissions() }
          }
          .buttonStyle(.borderedProminent)
          .disabled(vm.isBootstrappingPermissions)

          if !vm.fullDiskAccessGranted {
            Button("Relaunch App") { vm.relaunchApp() }
          }

          Spacer()

          Toggle(
            "Messages Relay · All Google accounts",
            isOn: Binding(
              get: { vm.multiConfig.messagesGmailEnabled },
              set: { enabled in
                vm.multiConfig.messagesGmailEnabled = enabled
                vm.googleRelaySwitchChanged()
              })
          )
          .toggleStyle(.switch)
          .disabled(
            vm.changingGoogleSwitch || vm.googleBusy || vm.isAuthenticating || vm.isRunningSmokeTest
              || vm.isSyncingContacts)
        }
      }

      RelayCard(
        title: "Rate Limits, Power & Schedule Guardrails",
        subtitle: "Prevent LAN/NAS saturation and pause heavy backfills on battery or quiet hours.",
        systemImage: "speedometer",
        tint: .purple
      ) {
        HStack(spacing: 8) {
          let t = vm.multiConfig.throttle
          RelayPill(
            text: t.maxItemsPerMinute > 0 ? "\(t.maxItemsPerMinute) items/min" : "Unlimited Rate",
            tint: t.maxItemsPerMinute > 0 ? .blue : .secondary
          )
          RelayPill(
            text: t.maxUploadMBPerSecond > 0
              ? "\(Int(t.maxUploadMBPerSecond)) MB/s Cap" : "Unlimited Speed",
            tint: t.maxUploadMBPerSecond > 0 ? .blue : .secondary
          )
          if t.batchCooldownSeconds > 0 {
            RelayPill(text: "\(Int(t.batchCooldownSeconds))s Cooldown", tint: .indigo)
          }
          if t.pauseOnBatteryPower || t.pauseInLowPowerMode {
            RelayPill(text: "Power Guard On", tint: .green)
          }
          if t.quietHoursEnabled {
            RelayPill(
              text: String(format: "Quiet %02d–%02d", t.quietHoursStartHour, t.quietHoursEndHour),
              tint: .indigo
            )
          }
          Spacer()
          Button("Configure Limits…") {
            showThrottleSheet = true
          }
          .controlSize(.small)
        }
      }

      RelayCard(
        title: "Configured Relays & Live Progress",
        subtitle:
          "Live unified status, throughput, pause/resume, and quick edit controls for every configured relay.",
        systemImage: "waveform.path.ecg",
        tint: .teal
      ) {
        if vm.relayProgressCards.isEmpty {
          Text("No relays enabled yet. Open Connections to add an account or storage.")
            .font(.callout)
            .foregroundStyle(.secondary)
        } else {
          VStack(spacing: 12) {
            ForEach(vm.relayProgressCards) { card in
              OverviewRelayProgressCard(
                card: card,
                vm: vm,
                onTogglePause: { vm.toggleRelayCardPause(id: card.id) },
                onRunOrStop: { vm.runRelayCardAction(id: card.id) },
                onEdit: { edit(card.editSection) }
              )
            }
          }
        }
      }

      if let offNAS = vm.offNASStatus {
        RelayCard(
          title: "Off-NAS Replication Marker",
          systemImage: offNAS.state == .ok ? "checkmark.icloud.fill" : "exclamationmark.icloud",
          tint: offNAS.state == .ok ? .green : .orange
        ) {
          HStack {
            RelayPill(
              text: offNAS.state.rawValue.uppercased(),
              tint: offNAS.state == .ok ? .green : .orange
            )
            Text(offNAS.detail)
              .font(.callout)
              .foregroundStyle(.secondary)
          }
        }
      }
    }
    .sheet(isPresented: $showThrottleSheet) {
      RelayThrottleSettingsSheet(vm: vm)
    }
  }

  private var localNetworkPermissionTitle: String {
    switch vm.localNetworkStatus {
    case .granted:
      return "Local Network (LAN): Authorized (LAN Immich / Bonjour / SMB reachable)"
    case .denied:
      return "Local Network (LAN): Denied — enable Mac Relay in System Settings -> Local Network"
    case .unknown:
      return "Local Network (LAN): Click Prompt / Check LAN to verify local server access"
    }
  }
}

private struct OverviewRelayProgressCard: View {
  let card: RelayCardSnapshot
  @ObservedObject var vm: RelayViewModel
  let onTogglePause: () -> Void
  let onRunOrStop: () -> Void
  let onEdit: () -> Void

  private var stateTint: Color {
    switch card.state {
    case .running, .syncing: return card.state == .syncing ? .blue : .green
    case .paused, .pausedPower, .pausedSchedule, .pausedRateLimit: return .orange
    case .idle: return .secondary
    case .pausedDiskFull, .permissionDenied, .destinationOffline, .degraded, .error: return .red
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(alignment: .top, spacing: 12) {
        RelayIconBadge(systemImage: card.systemImage, tint: card.tint, size: 36)

        VStack(alignment: .leading, spacing: 3) {
          HStack(spacing: 8) {
            Text(card.title)
              .font(.headline)
            RelayPill(text: card.state.displayLabel, tint: stateTint)
            if card.isBusy {
              ProgressView().controlSize(.mini)
            }
          }
          Text(card.destinationSummary)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
        }

        Spacer(minLength: 8)

        HStack(spacing: 6) {
          if card.id == "photos_archive" {
            if card.isBusy {
              Button("Stop") { onRunOrStop() }.controlSize(.small)
            } else if !vm.photosBackupPaused && vm.multiConfig.photos.enabled
              && vm.multiConfig.photos.liveWatchEnabled
            {
              Button("Pause") { onTogglePause() }.controlSize(.small)
            }
          } else if UUID(uuidString: card.id) == nil {
            Button(card.isPaused ? "Resume" : "Pause") { onTogglePause() }
              .controlSize(.small)
            Button(card.isBusy ? "Stop" : "Sync Now") { onRunOrStop() }
              .controlSize(.small)
          }
          Button("Edit") {
            onEdit()
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
        }
      }

      if let fraction = card.progressFraction {
        ProgressView(value: fraction)
          .progressViewStyle(.linear)
          .tint(card.isPaused ? .orange : card.tint)
      }

      HStack(spacing: 10) {
        Text(card.progressSummary)
          .font(.caption.weight(.medium))
          .foregroundStyle(.primary)
        Spacer()
        if let tp = card.throughputSummary {
          Text(tp)
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
      }

      if card.id == "photos_archive" {
        PhotosBackupStatus(vm: vm, showCounts: false)
      }
      if let op = card.activeOperation, !op.isEmpty,
        card.id != "photos_archive" || (!card.isPaused && vm.photosBackupFailure == nil)
      {
        Text(op)
          .font(.caption2)
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.middle)
      }

      if let err = card.errorMessage, !err.isEmpty {
        Text(err)
          .font(.caption2)
          .foregroundStyle(.red)
          .lineLimit(2)
      }
    }
    .padding(14)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .fill(Color(nsColor: .windowBackgroundColor).opacity(0.65))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .stroke(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 1)
    )
  }
}

private struct PermissionRow: View {
  let granted: Bool
  let title: String
  var secondaryLabel: String? = nil
  var secondaryAction: (() -> Void)? = nil
  let actionLabel: String
  let action: () -> Void

  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
        .font(.body)
        .foregroundStyle(granted ? .green : .orange)
      Text(title)
        .font(.callout)
      Spacer()
      if !granted {
        if let secondaryLabel, let secondaryAction {
          Button(secondaryLabel, action: secondaryAction)
            .controlSize(.small)
        }
        Button(actionLabel, action: action)
          .controlSize(.small)
      }
    }
  }
}
