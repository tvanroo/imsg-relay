import AdditionalSourcesCore
import IMsgCore
import IMsgRelayCore
import PhotosRelayCore
import RelayCore
import RelayReadModel
import SwiftUI

extension MessagesRelaySectionView {
  struct AttachmentsTabView: View {
    @ObservedObject var vm: RelayViewModel

    var body: some View {
      Form {
        Section("Media & Files") {
          Toggle("Relay images", isOn: $vm.config.relayImages)
            .onChange(of: vm.config.relayImages) { _, _ in vm.saveConfig() }

          Toggle(
            "Convert HEIC / HEIF photos to JPEG for Gmail inline previews",
            isOn: $vm.config.convertHeicToJpeg
          )
          .disabled(!vm.config.relayImages)
          .onChange(of: vm.config.convertHeicToJpeg) { _, _ in vm.saveConfig() }

          Toggle(
            "Relay other attachments (PDFs, videos, audio, documents)",
            isOn: $vm.config.relayOtherAttachments
          )
          .onChange(of: vm.config.relayOtherAttachments) { _, _ in vm.saveConfig() }

          Stepper(
            "Max attachment size: \(vm.config.maxAttachmentSizeMB) MB (Gmail limit is 25 MB)",
            value: $vm.config.maxAttachmentSizeMB,
            in: 1...24
          )
          .onChange(of: vm.config.maxAttachmentSizeMB) { _, _ in vm.saveConfig() }

          Text(
            "Omitted or oversized attachments leave a clear inline note in the email body so AI agents still know a file was shared."
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }
      }
      .formStyle(.grouped)
    }
  }

  struct ContactsSyncTabView: View {
    @ObservedObject var vm: RelayViewModel

    var body: some View {
      Form {
        Section("Contact Enrichment Sync (Apple / iCloud Contacts ↔ Google Contacts)") {
          Toggle(
            "Enable periodic contact enrichment sync", isOn: $vm.config.enableContactEnrichmentSync
          )
          .onChange(of: vm.config.enableContactEnrichmentSync) { _, _ in vm.saveConfig() }

          Toggle(
            "Two-way sync (also enrich Apple / iCloud Contacts from Google Contacts)",
            isOn: $vm.config.enableTwoWayContactSync
          )
          .onChange(of: vm.config.enableTwoWayContactSync) { _, _ in vm.saveConfig() }

          Toggle(
            "Update existing contacts only (never create new contacts)",
            isOn: $vm.config.updateExistingContactsOnly
          )
          .onChange(of: vm.config.updateExistingContactsOnly) { _, _ in vm.saveConfig() }

          Toggle(
            "Bridge phone-only Google Contacts with <phone>@imessage.local alias",
            isOn: $vm.config.bridgePhoneOnlyContactsWithAlias
          )
          .onChange(of: vm.config.bridgePhoneOnlyContactsWithAlias) { _, _ in vm.saveConfig() }

          TextField(
            "Google Contact Group for newly created contacts", text: $vm.config.contactGroupLabel
          )
          .textFieldStyle(.roundedBorder)
          .onChange(of: vm.config.contactGroupLabel) { _, _ in vm.saveConfig() }

          Stepper(
            "Sync interval: every \(vm.config.contactSyncIntervalMinutes) minutes",
            value: $vm.config.contactSyncIntervalMinutes,
            in: 15...1440,
            step: 15
          )
          .onChange(of: vm.config.contactSyncIntervalMinutes) { _, _ in vm.saveConfig() }

          Text(
            """
            Only inspects handles seen in your Messages conversations. If a contact already exists in Google \
            (matched by phone or email), it appends missing values without overwriting existing fields or \
            creating duplicates.
            """
          )
          .font(.caption)
          .foregroundStyle(.secondary)

          HStack {
            Button("Preview Changes (Dry Run)") {
              vm.runContactsSync(dryRun: true)
            }
            .disabled(
              vm.isSyncingContacts || !vm.isSignedIn || !vm.multiConfig.messagesGmailEnabled
                || !vm.config.enableContactEnrichmentSync)

            Button("Sync Now") {
              vm.runContactsSync(dryRun: false)
            }
            .buttonStyle(.borderedProminent)
            .disabled(
              vm.isSyncingContacts || !vm.isSignedIn || !vm.multiConfig.messagesGmailEnabled
                || !vm.config.enableContactEnrichmentSync)

            if vm.isSyncingContacts {
              ProgressView().controlSize(.small)
            }
          }
        }

        if let report = vm.contactSyncPreview {
          Section(report.dryRun ? "Dry-Run Preview" : "Last Sync Result") {
            Text(
              "Appended: \(report.appendedCount)  •  Created: \(report.createdCount)  •  Skipped: \(report.skippedCount)"
            )
            .fontWeight(.medium)
            let visible = report.actions.filter {
              if case .skip = $0 { return false }
              return true
            }
            if visible.isEmpty {
              if !vm.contactsAuthorized {
                Text(
                  "Apple Contacts access is not authorized yet — grant Contacts access in Overview or Account tab so names can be resolved."
                )
                .foregroundStyle(.orange)
              } else {
                Text("All named Messages contacts are already up to date in Google Contacts.")
                  .foregroundStyle(.secondary)
              }
            } else {
              ForEach(visible.prefix(30)) { item in
                Text("• \(item.summary)").font(.caption)
              }
            }
          }
        }
      }
      .formStyle(.grouped)
    }
  }

  struct OperationsTabView: View {
    @ObservedObject var vm: RelayViewModel

    var body: some View {
      Form {
        Section("Service Controls") {
          Toggle(
            "Dry-Run Mode (evaluate filters & log without importing to Gmail)",
            isOn: $vm.config.dryRun
          )
          .onChange(of: vm.config.dryRun) { _, _ in vm.saveConfig() }

          LaunchAtLoginControl(vm: vm)

          HStack {
            Button(
              vm.isPaused
                ? "Resume Primary" : (vm.isRelayRunning ? "Pause Primary" : "Start Primary")
            ) {
              vm.togglePause()
            }
            .buttonStyle(.borderedProminent)
            .disabled(vm.startingPrimary || !vm.isSignedIn || !vm.multiConfig.messagesGmailEnabled)

            if vm.isRelayRunning {
              Button("Stop") {
                Task { await vm.stopRelay() }
              }
            }
            Spacer()
            Button("Open Logs Folder") {
              vm.openLogsFolder()
            }
          }
        }

        Section("Historical Backfill") {
          HStack {
            DatePicker(
              "Backfill messages since:", selection: $vm.backfillSinceDate,
              displayedComponents: .date
            )
            if vm.isBackfilling {
              Button("Cancel", role: .destructive) {
                vm.cancelBackfill()
              }
              ProgressView().controlSize(.small)
            } else {
              Button("Run Backfill") {
                vm.runBackfill()
              }
              .disabled(
                !vm.isSignedIn || vm.isPaused || !vm.multiConfig.messagesGmailEnabled
                  || !(vm.config.relaySMS || vm.config.relayIMessages))
            }
          }
          Text(
            "Interrupted backfills (sleep, reboot, or app restart) automatically resume on launch unless 2+ consecutive crashes occur."
          )
          .font(.caption)
          .foregroundStyle(.secondary)
          if let prog = vm.backfillProgress {
            Text(
              """
              Scanned: \(prog.scannedMessages) • Relayed: \(prog.relayedEmails) \
              • Skipped: \(prog.skippedMessages) (\(prog.currentChatName))
              """
            )
            .font(.caption)
            .foregroundStyle(.secondary)
          }
        }

        Section("Recent Messages Activity") {
          if vm.activityLog.isEmpty {
            Text("No relay activity yet.").foregroundStyle(.secondary)
          } else {
            List(vm.activityLog.prefix(50)) { event in
              HStack(alignment: .top, spacing: 8) {
                Text(event.timestamp, style: .time)
                  .font(.caption2.monospacedDigit())
                  .foregroundStyle(.secondary)
                Text(event.summary)
                  .font(.caption)
                  .foregroundStyle(
                    event.level == .error ? .red : (event.level == .warning ? .orange : .primary))
              }
            }
            .frame(minHeight: 140)
          }
        }
      }
      .formStyle(.grouped)
    }
  }
}
