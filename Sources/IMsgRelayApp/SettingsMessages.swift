import AdditionalSourcesCore
import IMsgCore
import IMsgRelayCore
import PhotosRelayCore
import RelayCore
import RelayReadModel
import SwiftUI

struct MessagesRelaySectionView: View {
  let primary: Bool
  @ObservedObject var vm: RelayViewModel

  var body: some View {
    TabView {
      if !primary {
        GoogleAccountsView(vm: vm)
          .tabItem { Label("Accounts", systemImage: "person.2") }
      }
      AccountTabView(vm: vm)
        .tabItem { Label("Primary", systemImage: "person.crop.circle.badge.checkmark") }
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
    }
    .padding(12)
  }
}

private struct AccountTabView: View {
  @ObservedObject var vm: RelayViewModel

  var body: some View {
    Form {
      Section {
        GoogleSyncControl(vm: vm)
      }

      Section("Primary account sources") {
        MessagesSourceControl(config: $vm.config, save: vm.saveConfig)
        Toggle("Apple Contacts → Google Contacts", isOn: $vm.config.enableContactEnrichmentSync)
          .onChange(of: vm.config.enableContactEnrichmentSync) { _, _ in vm.saveConfig() }

      }

      Section("Voicemail archive") {
        VoicemailGmailSettings(vm: vm, account: nil)
      }

      Section("Google OAuth Setup") {
        Picker("Account Type", selection: $vm.config.accountType) {
          ForEach(GoogleAccountType.allCases, id: \.self) { type in
            Text(type.displayName).tag(type)
          }
        }
        .onChange(of: vm.config.accountType) { _, _ in vm.saveConfig() }

        TextField(
          "OAuth Client ID", text: $vm.config.oauthClientID,
          prompt: Text("xxxx.apps.googleusercontent.com")
        )
        .textFieldStyle(.roundedBorder)
        .onSubmit { vm.saveConfig() }

        HStack {
          SecureField(
            vm.hasStoredClientSecret
              ? "Client Secret saved in Keychain (enter to replace)"
              : "OAuth Client Secret (optional for Desktop PKCE)",
            text: $vm.clientSecretInput
          )
          .textFieldStyle(.roundedBorder)
          Button("Save Secret") { vm.saveClientSecret() }
            .disabled(vm.clientSecretInput.isEmpty)
        }

        Text(
          vm.config.accountType == .workspace
            ? "An internal Workspace sign-in is limited to your organization. Use an external client for personal Gmail."
            : "Personal Gmail: set OAuth Consent Screen Publishing Status to Production to avoid 7-day refresh token expiration."
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }

      Section("Setup Checklist") {
        HStack {
          Image(
            systemName: vm.fullDiskAccessGranted
              ? "checkmark.circle.fill" : "exclamationmark.circle.fill"
          )
          .foregroundStyle(vm.fullDiskAccessGranted ? .green : .orange)
          Text(
            vm.fullDiskAccessGranted
              ? "1. Messages database is readable"
              : "1. Full Disk Access: Required to read Messages"
          )
          Spacer()
          if !vm.fullDiskAccessGranted {
            Button("Open Settings") { vm.openFullDiskAccessSettings() }
          }
        }

        HStack {
          Image(
            systemName: vm.contactsAuthorized
              ? "checkmark.circle.fill" : "exclamationmark.circle.fill"
          )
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
          Image(
            systemName: vm.isSignedIn ? "checkmark.circle.fill" : "exclamationmark.circle.fill"
          )
          .foregroundStyle(vm.isSignedIn ? .green : .orange)
          Text(
            vm.isSignedIn
              ? "3. Google Account: Connected (\(vm.config.userEmail))"
              : "3. Google Account: Not signed in"
          )
          Spacer()
          if vm.isSignedIn {
            Button("Sign Out", role: .destructive) { vm.signOut() }
              .disabled(
                vm.isAuthenticating || vm.googleBusy || vm.isSyncingContacts
                  || vm.isRunningSmokeTest)
          }
          Button(vm.isSignedIn ? "Re-authenticate" : "Sign in with Google") {
            vm.signInWithGoogle()
          }
          .buttonStyle(.borderedProminent)
          .disabled(vm.isAuthenticating || vm.googleBusy)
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
            .disabled(
              !vm.isSignedIn || vm.isRunningSmokeTest || !vm.multiConfig.messagesGmailEnabled
                || !vm.config.enableContactEnrichmentSync
                || !(vm.config.relaySMS || vm.config.relayIMessages))
        }
        if let result = vm.smokeTestResult {
          Text(result)
            .font(.caption)
            .foregroundStyle(.green)
        }
      }

      Section("My Identity (for AI Context)") {
        TextField(
          "My Display Name", text: $vm.config.myDisplayName, prompt: Text("e.g. Alex Rivera")
        )
        .textFieldStyle(.roundedBorder)
        .onChange(of: vm.config.myDisplayName) { _, _ in vm.saveConfig() }

        TextField(
          "My Phone Numbers / Aliases (comma-separated)",
          text: Binding(
            get: { vm.config.myHandles.joined(separator: ", ") },
            set: { newValue in
              vm.config.myHandles =
                newValue
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
              vm.saveConfig()
            }
          ),
          prompt: Text("+15550100100")
        )
        .textFieldStyle(.roundedBorder)

        Text(
          """
          Any messages or participants matching these handles (plus your Apple Contact card matching \
          \(vm.config.userEmail.isEmpty ? "your email" : vm.config.userEmail)) are attributed directly to Me \
          <\(vm.config.userEmail.isEmpty ? "your email" : vm.config.userEmail)> instead of @imessage.local.
          """
        )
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

private struct GmailThreadingTabView: View {
  @ObservedObject var vm: RelayViewModel

  var body: some View {
    Form {
      Section("Labels & Inbox Behavior") {
        TextField("Root Gmail Label", text: $vm.config.rootLabel)
          .textFieldStyle(.roundedBorder)
          .onChange(of: vm.config.rootLabel) { _, _ in vm.saveConfig() }

        Toggle(
          "Add sub-labels (e.g. \(vm.config.rootLabel)/Group, \(vm.config.rootLabel)/SMS)",
          isOn: $vm.config.addServiceSublabels
        )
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
            Text(
              vm.config.sameSenderBatchWindowSeconds == 0
                ? "Off (1 email per text)" : "\(vm.config.sameSenderBatchWindowSeconds)s"
            )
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
          Text(
            """
            Batches consecutive texts from the same person; flushes immediately when the other person replies so \
            exchanges read like normal email.
            """
          )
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

        Toggle(
          "Exclude 2FA / OTP verification codes & short-code senders",
          isOn: $vm.config.excludeOTPAndShortCodes
        )
        .onChange(of: vm.config.excludeOTPAndShortCodes) { _, _ in vm.saveConfig() }

        Toggle("Relay Tapback reactions (Loved, Liked, etc.)", isOn: $vm.config.relayTapbacks)
          .onChange(of: vm.config.relayTapbacks) { _, _ in vm.saveConfig() }

        Toggle("Relay message edits & unsends", isOn: $vm.config.relayEditsAndUnsends)
          .onChange(of: vm.config.relayEditsAndUnsends) { _, _ in vm.saveConfig() }
      }

      Section(
        vm.config.filterMode == .denylist
          ? "Excluded Senders / Handles" : "Allowed Senders / Handles"
      ) {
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

        let handleList =
          vm.config.filterMode == .denylist
          ? vm.config.excludedHandles : vm.config.includedHandles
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
