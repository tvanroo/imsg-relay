import IMsgCore
import IMsgRelayCore
import SwiftUI

struct SettingsView: View {
  @ObservedObject var vm: RelayViewModel

  var body: some View {
    TabView {
      AccountTabView(vm: vm)
        .tabItem { Label("Account", systemImage: "person.crop.circle.badge.checkmark") }

      GmailThreadingTabView(vm: vm)
        .tabItem { Label("Gmail", systemImage: "envelope.badge") }

      FiltersTabView(vm: vm)
        .tabItem { Label("Filters", systemImage: "line.3.horizontal.decrease.circle") }

      AttachmentsTabView(vm: vm)
        .tabItem { Label("Attachments", systemImage: "paperclip") }

      ContactsSyncTabView(vm: vm)
        .tabItem { Label("Contacts", systemImage: "person.2.wave.2") }

      OperationsTabView(vm: vm)
        .tabItem { Label("Backfill & Logs", systemImage: "clock.arrow.circlepath") }

      ReadmeGuideView(vm: vm)
        .tabItem { Label("README", systemImage: "book.pages") }
    }
    .padding(16)
    .frame(minWidth: 680, minHeight: 520)
    .overlay(alignment: .bottom) {
      if let err = vm.lastError {
        HStack(spacing: 10) {
          Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(.yellow)
          Text(friendlyErrorText(err))
            .font(.caption)
            .lineLimit(3)
          Spacer()
          if err.contains("code: 23") || err.localizedCaseInsensitiveContains("authorization denied") {
            Button("Open Full Disk Access") {
              vm.openFullDiskAccessSettings()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
          } else if let url = vm.extractActivationURL(from: err) {
            Button("Enable API in Google Cloud") {
              #if os(macOS)
                NSWorkspace.shared.open(url)
              #endif
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
          }
          Button("Dismiss") { vm.lastError = nil }
            .buttonStyle(.borderless)
            .font(.caption)
        }
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .padding(12)
      }
    }
  }

  private func friendlyErrorText(_ raw: String) -> String {
    if raw.contains("code: 23") || raw.localizedCaseInsensitiveContains("authorization denied") {
      return "Full Disk Access required to read Messages (chat.db). Enable iMsg Relay in System Settings → Privacy & Security → Full Disk Access, then quit & reopen."
    }
    if raw.contains("SERVICE_DISABLED") {
      return "A required Google Cloud API (Gmail API or People API) is disabled in your project. Click Enable API in Google Cloud, wait ~30s, and retry."
    }
    return raw
  }
}

// MARK: - 1. Account & OAuth Tab

private struct AccountTabView: View {
  @ObservedObject var vm: RelayViewModel

  var body: some View {
    Form {
      Section("Google OAuth Setup") {
        Picker("Account Type", selection: $vm.config.accountType) {
          ForEach(GoogleAccountType.allCases, id: \.self) { type in
            Text(type.displayName).tag(type)
          }
        }
        .onChange(of: vm.config.accountType) { _, _ in vm.saveConfig() }

        TextField("OAuth Client ID", text: $vm.config.oauthClientID, prompt: Text("xxxx.apps.googleusercontent.com"))
          .textFieldStyle(.roundedBorder)
          .onSubmit { vm.saveConfig() }

        HStack {
          SecureField(
            vm.hasStoredClientSecret ? "Client Secret saved in Keychain (enter to replace)" : "OAuth Client Secret (optional for Desktop PKCE)",
            text: $vm.clientSecretInput
          )
          .textFieldStyle(.roundedBorder)
          Button("Save Secret") { vm.saveClientSecret() }
            .disabled(vm.clientSecretInput.isEmpty)
        }

        Text(
          vm.config.accountType == .workspace
            ? "Google Workspace: set OAuth Consent Screen to Internal in Google Cloud Console. Refresh tokens persist indefinitely."
            : "Personal Gmail: set OAuth Consent Screen Publishing Status to Production to avoid 7-day refresh token expiration."
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }

      Section("Setup Checklist") {
        HStack {
          Image(systemName: vm.fullDiskAccessGranted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
            .foregroundStyle(vm.fullDiskAccessGranted ? .green : .orange)
          Text(vm.fullDiskAccessGranted ? "1. Full Disk Access: Granted" : "1. Full Disk Access: Required to read Messages")
          Spacer()
          if !vm.fullDiskAccessGranted {
            Button("Open Settings") { vm.openFullDiskAccessSettings() }
          }
        }

        HStack {
          Image(systemName: vm.contactsAuthorized ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
            .foregroundStyle(vm.contactsAuthorized ? .green : .orange)
          Text(
            vm.contactsAuthorized
              ? "2. Apple Contacts: Authorized (\(vm.indexedContactHandles) handles indexed)"
              : "2. Apple Contacts: Not authorized (names won't resolve)"
          )
          Spacer()
          if !vm.contactsAuthorized {
            Button("Grant Access") { vm.requestContactsPermission() }
            Button("Open Settings") { vm.openContactsSettings() }
          }
        }

        HStack {
          Image(systemName: vm.isSignedIn ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
            .foregroundStyle(vm.isSignedIn ? .green : .orange)
          Text(vm.isSignedIn ? "3. Google Account: Connected (\(vm.config.userEmail))" : "3. Google Account: Not signed in")
          Spacer()
          if vm.isSignedIn {
            Button("Sign Out", role: .destructive) { vm.signOut() }
          }
          Button(vm.isSignedIn ? "Re-authenticate" : "Sign in with Google") {
            vm.signInWithGoogle()
          }
          .buttonStyle(.borderedProminent)
          .disabled(vm.isAuthenticating)
        }

        HStack {
          Image(systemName: vm.smokeTestResult != nil ? "checkmark.circle.fill" : "play.circle")
            .foregroundStyle(vm.smokeTestResult != nil ? .green : .secondary)
          Text("4. Live End-to-End Verification (Gmail + Threading + People API)")
          Spacer()
          if vm.isRunningSmokeTest {
            ProgressView().controlSize(.small)
          }
          Button("Run Smoke Test") { vm.runLiveSmokeTest() }
            .disabled(!vm.isSignedIn || vm.isRunningSmokeTest)
        }
        if let result = vm.smokeTestResult {
          Text(result)
            .font(.caption)
            .foregroundStyle(.green)
        }
      }

      Section("My Identity (for AI Context)") {
        TextField("My Display Name", text: $vm.config.myDisplayName, prompt: Text("e.g. Alex Rivera"))
          .textFieldStyle(.roundedBorder)
          .onChange(of: vm.config.myDisplayName) { _, _ in vm.saveConfig() }

        TextField(
          "My Phone Numbers / Aliases (comma-separated)",
          text: Binding(
            get: { vm.config.myHandles.joined(separator: ", ") },
            set: { newValue in
              vm.config.myHandles = newValue
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
              vm.saveConfig()
            }
          ),
          prompt: Text("+15550100100")
        )
        .textFieldStyle(.roundedBorder)

        Text("Any messages or participants matching these handles (plus your Apple Contact card matching \(vm.config.userEmail.isEmpty ? "your email" : vm.config.userEmail)) are attributed directly to Me <\(vm.config.userEmail.isEmpty ? "your email" : vm.config.userEmail)> instead of @imessage.local.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      if let stats = vm.stats {
        Section("Relay Summary") {
          LabeledContent("Messages Relayed", value: "\(stats.totalRelayedMessages)")
          LabeledContent("Tracked Gmail Threads", value: "\(stats.trackedThreads)")
          LabeledContent("Enriched Contacts", value: "\(stats.syncedContacts)")
          LabeledContent("Last Chat DB ROWID", value: "\(stats.lastRowID)")
        }
      }
    }
    .formStyle(.grouped)
  }
}

// MARK: - 2. Gmail & Threading Tab

private struct GmailThreadingTabView: View {
  @ObservedObject var vm: RelayViewModel

  var body: some View {
    Form {
      Section("Labels & Inbox Behavior") {
        TextField("Root Gmail Label", text: $vm.config.rootLabel)
          .textFieldStyle(.roundedBorder)
          .onChange(of: vm.config.rootLabel) { _, _ in vm.saveConfig() }

        Toggle("Add sub-labels (e.g. \(vm.config.rootLabel)/Group, \(vm.config.rootLabel)/SMS)", isOn: $vm.config.addServiceSublabels)
          .onChange(of: vm.config.addServiceSublabels) { _, _ in vm.saveConfig() }

        Toggle("Skip Inbox (archive immediately under label)", isOn: $vm.config.skipInbox)
          .onChange(of: vm.config.skipInbox) { _, _ in vm.saveConfig() }

        Toggle("Mark relayed messages as read", isOn: $vm.config.markAsRead)
          .onChange(of: vm.config.markAsRead) { _, _ in vm.saveConfig() }
      }

      Section("Natural Email Threading & Rollover") {
        VStack(alignment: .leading, spacing: 4) {
          HStack {
            Text("Same-Sender Burst Batch Window")
            Spacer()
            Text(vm.config.sameSenderBatchWindowSeconds == 0 ? "Off (1 email per text)" : "\(vm.config.sameSenderBatchWindowSeconds)s")
              .foregroundStyle(.secondary)
          }
          Slider(
            value: Binding(
              get: { Double(vm.config.sameSenderBatchWindowSeconds) },
              set: {
                vm.config.sameSenderBatchWindowSeconds = Int($0)
                vm.saveConfig()
              }
            ),
            in: 0...180,
            step: 15
          )
          Text("Batches consecutive texts from the same person; flushes immediately when the other person replies so exchanges read like normal email.")
            .font(.caption)
            .foregroundStyle(.secondary)
        }

        Stepper(
          "Roll over thread after \(vm.config.threadRolloverLimit) emails (Gmail cap is 100)",
          value: $vm.config.threadRolloverLimit,
          in: 20...98,
          step: 5
        )
        .onChange(of: vm.config.threadRolloverLimit) { _, _ in vm.saveConfig() }

        Stepper(
          "Include last \(vm.config.rolloverRecapMessageCount) messages in rollover continuation header",
          value: $vm.config.rolloverRecapMessageCount,
          in: 3...25
        )
        .onChange(of: vm.config.rolloverRecapMessageCount) { _, _ in vm.saveConfig() }
      }
    }
    .formStyle(.grouped)
  }
}

// MARK: - 3. Filters & Exclusions Tab

private struct FiltersTabView: View {
  @ObservedObject var vm: RelayViewModel
  @State private var newHandle = ""
  @State private var newKeyword = ""

  var body: some View {
    Form {
      Section("Filter Mode & Noise Reduction") {
        Picker("Mode", selection: $vm.config.filterMode) {
          ForEach(RelayFilterMode.allCases, id: \.self) { mode in
            Text(mode.displayName).tag(mode)
          }
        }
        .onChange(of: vm.config.filterMode) { _, _ in vm.saveConfig() }

        Toggle("Exclude 2FA / OTP verification codes & short-code senders", isOn: $vm.config.excludeOTPAndShortCodes)
          .onChange(of: vm.config.excludeOTPAndShortCodes) { _, _ in vm.saveConfig() }

        Toggle("Relay Tapback reactions (Loved, Liked, etc.)", isOn: $vm.config.relayTapbacks)
          .onChange(of: vm.config.relayTapbacks) { _, _ in vm.saveConfig() }

        Toggle("Relay message edits & unsends", isOn: $vm.config.relayEditsAndUnsends)
          .onChange(of: vm.config.relayEditsAndUnsends) { _, _ in vm.saveConfig() }
      }

      Section(vm.config.filterMode == .denylist ? "Excluded Senders / Handles" : "Allowed Senders / Handles") {
        HStack {
          TextField("Phone number (+15551234567) or email", text: $newHandle)
            .textFieldStyle(.roundedBorder)
          Button("Add") {
            let trimmed = newHandle.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            if vm.config.filterMode == .denylist {
              vm.config.excludedHandles.append(trimmed)
            } else {
              vm.config.includedHandles.append(trimmed)
            }
            newHandle = ""
            vm.saveConfig()
          }
        }

        let handleList = vm.config.filterMode == .denylist ? vm.config.excludedHandles : vm.config.includedHandles
        ForEach(Array(handleList.enumerated()), id: \.offset) { idx, item in
          HStack {
            Text(item)
            Spacer()
            Button(role: .destructive) {
              if vm.config.filterMode == .denylist {
                vm.config.excludedHandles.remove(at: idx)
              } else {
                vm.config.includedHandles.remove(at: idx)
              }
              vm.saveConfig()
            } label: {
              Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
          }
        }

        if !vm.recentChats.isEmpty {
          Menu("Quick-add from recent chats…") {
            ForEach(vm.recentChats.prefix(20), id: \.id) { chat in
              Button("\(chat.name) (\(chat.identifier))") {
                if vm.config.filterMode == .denylist {
                  if !vm.config.excludedChatIdentifiers.contains(chat.identifier) {
                    vm.config.excludedChatIdentifiers.append(chat.identifier)
                  }
                } else {
                  if !vm.config.includedChatIdentifiers.contains(chat.identifier) {
                    vm.config.includedChatIdentifiers.append(chat.identifier)
                  }
                }
                vm.saveConfig()
              }
            }
          }
        }
      }

      Section("Excluded Keywords or /regex/") {
        HStack {
          TextField("Keyword or /pattern/", text: $newKeyword)
            .textFieldStyle(.roundedBorder)
          Button("Add") {
            let trimmed = newKeyword.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            vm.config.excludedKeywords.append(trimmed)
            newKeyword = ""
            vm.saveConfig()
          }
        }
        ForEach(Array(vm.config.excludedKeywords.enumerated()), id: \.offset) { idx, kw in
          HStack {
            Text(kw)
            Spacer()
            Button(role: .destructive) {
              vm.config.excludedKeywords.remove(at: idx)
              vm.saveConfig()
            } label: {
              Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
          }
        }
      }
    }
    .formStyle(.grouped)
  }
}

// MARK: - 4. Attachments Tab

private struct AttachmentsTabView: View {
  @ObservedObject var vm: RelayViewModel

  var body: some View {
    Form {
      Section("Media & Files") {
        Toggle("Relay images", isOn: $vm.config.relayImages)
          .onChange(of: vm.config.relayImages) { _, _ in vm.saveConfig() }

        Toggle("Convert HEIC / HEIF photos to JPEG for Gmail inline previews", isOn: $vm.config.convertHeicToJpeg)
          .disabled(!vm.config.relayImages)
          .onChange(of: vm.config.convertHeicToJpeg) { _, _ in vm.saveConfig() }

        Toggle("Relay other attachments (PDFs, videos, audio, documents)", isOn: $vm.config.relayOtherAttachments)
          .onChange(of: vm.config.relayOtherAttachments) { _, _ in vm.saveConfig() }

        Stepper(
          "Max attachment size: \(vm.config.maxAttachmentSizeMB) MB (Gmail limit is 25 MB)",
          value: $vm.config.maxAttachmentSizeMB,
          in: 1...24
        )
        .onChange(of: vm.config.maxAttachmentSizeMB) { _, _ in vm.saveConfig() }

        Text("Omitted or oversized attachments leave a clear inline note in the email body so AI agents still know a file was shared.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
    .formStyle(.grouped)
  }
}

// MARK: - 5. Contacts Sync Tab

private struct ContactsSyncTabView: View {
  @ObservedObject var vm: RelayViewModel

  var body: some View {
    Form {
      Section("Contact Enrichment Sync (Apple / iCloud Contacts ↔ Google Contacts)") {
        Toggle("Enable periodic contact enrichment sync", isOn: $vm.config.enableContactEnrichmentSync)
          .onChange(of: vm.config.enableContactEnrichmentSync) { _, _ in vm.saveConfig() }

        Toggle("Two-way sync (also enrich Apple / iCloud Contacts from Google Contacts)", isOn: $vm.config.enableTwoWayContactSync)
          .onChange(of: vm.config.enableTwoWayContactSync) { _, _ in vm.saveConfig() }

        Toggle("Update existing contacts only (never create new contacts)", isOn: $vm.config.updateExistingContactsOnly)
          .onChange(of: vm.config.updateExistingContactsOnly) { _, _ in vm.saveConfig() }

        Toggle("Bridge phone-only Google Contacts with <phone>@imessage.local alias", isOn: $vm.config.bridgePhoneOnlyContactsWithAlias)
          .onChange(of: vm.config.bridgePhoneOnlyContactsWithAlias) { _, _ in vm.saveConfig() }

        TextField("Google Contact Group for newly created contacts", text: $vm.config.contactGroupLabel)
          .textFieldStyle(.roundedBorder)
          .onChange(of: vm.config.contactGroupLabel) { _, _ in vm.saveConfig() }

        Stepper(
          "Sync interval: every \(vm.config.contactSyncIntervalMinutes) minutes",
          value: $vm.config.contactSyncIntervalMinutes,
          in: 15...1440,
          step: 15
        )
        .onChange(of: vm.config.contactSyncIntervalMinutes) { _, _ in vm.saveConfig() }

        Text("Only inspects handles seen in your iMessage chats. If a contact already exists in Google (matched by phone or email), it appends missing values without overwriting existing fields or creating duplicates.")
          .font(.caption)
          .foregroundStyle(.secondary)

        HStack {
          Button("Preview Changes (Dry Run)") {
            vm.runContactsSync(dryRun: true)
          }
          .disabled(vm.isSyncingContacts || !vm.isSignedIn)

          Button("Sync Now") {
            vm.runContactsSync(dryRun: false)
          }
          .buttonStyle(.borderedProminent)
          .disabled(vm.isSyncingContacts || !vm.isSignedIn)

          if vm.isSyncingContacts {
            ProgressView().controlSize(.small)
          }
        }
      }

      if let report = vm.contactSyncPreview {
        Section(report.dryRun ? "Dry-Run Preview" : "Last Sync Result") {
          Text("Appended: \(report.appendedCount)  •  Created: \(report.createdCount)  •  Skipped: \(report.skippedCount)")
            .fontWeight(.medium)
          let visible = report.actions.filter {
            if case .skip = $0 { return false }
            return true
          }
          if visible.isEmpty {
            if !vm.contactsAuthorized {
              Text("Apple Contacts access is not authorized yet — grant Contacts access in Account tab (or System Settings → Privacy & Security → Contacts) so names can be resolved.")
                .foregroundStyle(.orange)
            } else {
              Text("All named iMessage contacts are already up to date in Google Contacts.")
                .foregroundStyle(.secondary)
            }
          } else {
            ForEach(visible.prefix(30)) { item in
              Text("• \(item.summary)")
                .font(.caption)
            }
          }
        }
      }
    }
    .formStyle(.grouped)
  }
}

// MARK: - 6. Backfill, Service & Activity Log Tab

private struct OperationsTabView: View {
  @ObservedObject var vm: RelayViewModel

  var body: some View {
    Form {
      Section("Service Controls") {
        Toggle("Dry-Run Mode (evaluate filters & log without importing to Gmail)", isOn: $vm.config.dryRun)
          .onChange(of: vm.config.dryRun) { _, _ in vm.saveConfig() }

        Toggle(
          "Launch at Login (macOS LaunchAgent)",
          isOn: Binding(
            get: { vm.launchAgentInstalled },
            set: { vm.setLaunchAtLogin($0) }
          )
        )

        HStack {
          Button(vm.isRelayRunning ? (vm.isPaused ? "Resume Relay" : "Pause Relay") : "Start Relay") {
            vm.togglePause()
          }
          .buttonStyle(.borderedProminent)
          .disabled(!vm.isSignedIn)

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
          DatePicker("Backfill messages since:", selection: $vm.backfillSinceDate, displayedComponents: .date)
          if vm.isBackfilling {
            Button("Cancel", role: .destructive) {
              vm.cancelBackfill()
            }
            ProgressView().controlSize(.small)
          } else {
            Button("Run Backfill") {
              vm.runBackfill()
            }
            .disabled(!vm.isSignedIn)
          }
        }
        Text("Interrupted backfills (sleep, reboot, or app restart) automatically resume on launch unless 2+ consecutive crashes occur.")
          .font(.caption)
          .foregroundStyle(.secondary)
        if let prog = vm.backfillProgress {
          Text("Scanned: \(prog.scannedMessages) • Relayed: \(prog.relayedEmails) • Skipped: \(prog.skippedMessages) (\(prog.currentChatName))")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }

      Section("Recent Activity") {
        if vm.activityLog.isEmpty {
          Text("No relay activity yet.")
            .foregroundStyle(.secondary)
        } else {
          List(vm.activityLog.prefix(50)) { event in
            HStack(alignment: .top, spacing: 8) {
              Text(event.timestamp, style: .time)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
              Text(event.summary)
                .font(.caption)
                .foregroundStyle(event.level == .error ? .red : (event.level == .warning ? .orange : .primary))
            }
          }
          .frame(minHeight: 140)
        }
      }
    }
    .formStyle(.grouped)
  }
}
