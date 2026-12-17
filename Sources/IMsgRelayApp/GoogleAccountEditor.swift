import Foundation
import IMsgCore
import IMsgRelayCore
import SwiftUI

struct GoogleAccountEditor: View {
  @ObservedObject var vm: RelayViewModel
  @Environment(\.dismiss) private var dismiss
  private let original: GoogleDestination?
  @State private var draft: GoogleDestination
  @State private var secret = ""
  @State private var imapPassword = ""
  @State private var checkingIMAP = false
  @State private var showChatFilters = false
  @State private var showAdvancedIMAP = false
  @State private var reconnect = false
  @State private var signInTask: Task<Void, Never>?

  init(vm: RelayViewModel, account: GoogleDestination) {
    self.vm = vm
    let existing = vm.googleDestinations.first { $0.id == account.id }
    original = existing
    var initial = existing.map { VoicemailGmailController.shared.selection(for: $0) } ?? account
    if existing == nil {
      initial.config.beginMessageSetup()
    }
    _showChatFilters = State(initialValue: initial.config.hasChatFilters)
    _draft = State(initialValue: initial)
  }

  private var clientID: String {
    (draft.reusePrimaryClient ? vm.config.oauthClientID : draft.config.oauthClientID)
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var needsSignIn: Bool {
    guard let original, vm.googleConnected.contains(draft.id) else { return true }
    return reconnect || !secret.isEmpty || !imapPassword.isEmpty
      || draft.reusePrimaryClient != original.reusePrimaryClient
      || draft.config.gmailTransport != original.config.gmailTransport
      || draft.config.imapHost != original.config.imapHost
      || draft.config.imapPort != original.config.imapPort
      || clientID != original.config.oauthClientID
      || draft.requiresGoogleOAuth != original.requiresGoogleOAuth
      || draft.usesIMAPForMessages != original.usesIMAPForMessages
      || draft.hasContacts != original.hasContacts
  }

  private var prepared: GoogleDestination {
    var account = draft
    account.name = account.name.trimmingCharacters(in: .whitespacesAndNewlines)
    account.config.userEmail = account.config.userEmail.trimmingCharacters(
      in: .whitespacesAndNewlines)
    account.config.oauthClientID = clientID
    let host = account.config.imapHost.trimmingCharacters(in: .whitespacesAndNewlines)
    account.config.imapHost = host.isEmpty ? IMAPGmailClient.defaultGmailHost : host
    account.config.rootLabel = account.config.rootLabel.trimmingCharacters(
      in: .whitespacesAndNewlines)
    account.config.voicemailLabel = account.config.voicemailLabel.trimmingCharacters(
      in: .whitespacesAndNewlines)
    account.preserveActivation(from: original)
    return account
  }

  private var canUseSavedPassword: Bool {
    guard let original, prepared.matchesIMAPServer(of: original) else { return false }
    return vm.hasSavedIMAPPassword(for: prepared)
  }

  private var validationMessage: String? {
    // Check the policy as it would run, before opening the browser. Saving does not activate it.
    var candidate = prepared
    candidate.isEnabled = true
    let previous = original.map { VoicemailGmailController.shared.selection(for: $0) }
    if let issue = candidate.voicemailEditIssue(previousSelection: previous) { return issue }
    let others = vm.googleDestinations.filter { $0.id != candidate.id }
    do {
      try GoogleDestinationsStore.validate(others + [candidate], primaryEmail: vm.config.userEmail)
      return candidate.usesIMAPForMessages
        ? IMAPSetup.issue(account: candidate, password: imapPassword, saved: canUseSavedPassword)
        : nil
    } catch GoogleDestinationError.missingClient where candidate.usesIMAPForMessages {
      return
        "Contacts needs a Google sign-in. Set it up below or turn off contact enrichment for mail only."
    } catch {
      return error.localizedDescription
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        RelayIconBadge(systemImage: "person.crop.circle.badge.checkmark")
        VStack(alignment: .leading, spacing: 2) {
          Text(original == nil ? "Add Google account" : "Edit Google account")
            .font(.title2.weight(.semibold))
          if original == nil {
            Text("Enable this account after saving.").foregroundStyle(.secondary)
          }
        }
        Spacer()
      }
      .padding(18)
      Divider()
      ScrollViewReader { scroll in
        Form {
          accountFields
          Section("Sources") {
            MessagesSourceControl(config: $draft.config)
            if draft.hasMessages {
              TextField("Messages label", text: $draft.config.rootLabel)
            }
            Toggle("Voicemail", isOn: $draft.hasVoicemail)
            if draft.hasVoicemail {
              TextField("Voicemail label", text: $draft.config.voicemailLabel)
            }
          }
          if draft.hasMessages {
            GoogleChatSelection(vm: vm, config: $draft.config, expanded: $showChatFilters)
          }
          Section("Contact enrichment") {
            Toggle(
              "Apple Contacts → Google Contacts", isOn: $draft.config.enableContactEnrichmentSync)
            if draft.hasContacts {
              Toggle(
                "Update existing Google contacts only",
                isOn: $draft.config.updateExistingContactsOnly
              )
              if draft.usesIMAPForMessages {
                Text("Contact updates require Google sign-in even when mail uses IMAP.")
                  .font(.callout).foregroundStyle(.secondary)
              }
              Label(GoogleAccountsView.contactNotice, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            }
          }
          authenticationFields
        }
        .formStyle(.grouped)
        .disabled(vm.googleBusy || checkingIMAP)
        .onChange(of: draft.usesIMAPForMessages) { _, _ in imapPassword = "" }
        .onChange(of: draft) { _, _ in vm.googleError = nil }
        Divider()
        footer(scroll)
      }
    }
    .frame(width: 570, height: 585)
    .background(Color(nsColor: .windowBackgroundColor))
    .interactiveDismissDisabled(vm.googleBusy)
  }

  private var accountFields: some View {
    Section("Destination") {
      if original != nil {
        LabeledContent("Google account", value: draft.config.userEmail)
      } else {
        TextField(
          "Google account", text: $draft.config.userEmail, prompt: Text("Email used to sign in")
        )
        .autocorrectionDisabled()
      }
      TextField("Name", text: $draft.name, prompt: Text("Optional"))
      Picker("Account type", selection: $draft.config.accountType) {
        Text("Personal").tag(GoogleAccountType.personal)
        Text("Workspace").tag(GoogleAccountType.workspace)
      }
      .pickerStyle(.segmented)
      .onChange(of: draft.config.accountType) { _, newType in
        if original == nil {
          draft.config.gmailTransport = newType == .personal ? .imapAppPassword : .gmailAPI
        }
      }
    }
  }

  private var authenticationFields: some View {
    Group {
      if draft.hasMessages || draft.hasVoicemail {
        Section("Mail delivery method") {
          Picker("Delivery", selection: $draft.config.gmailTransport) {
            Text("IMAP with app password").tag(GmailTransportMode.imapAppPassword)
            Text("Google OAuth (Gmail API)").tag(GmailTransportMode.gmailAPI)
          }

          if draft.usesIMAPForMessages {
            IMAPSetupView(
              account: prepared,
              saved: canUseSavedPassword,
              password: $imapPassword,
              checking: $checkingIMAP,
              check: { account, password in
                try await vm.checkIMAP(account, password: password)
              },
              useOAuth: { draft.config.gmailTransport = .gmailAPI }
            )
            .onChange(of: imapPassword) { _, value in if !value.isEmpty { vm.googleError = nil } }
            .onChange(of: draft.config.imapHost) { _, _ in imapPassword = "" }
            .onChange(of: draft.config.imapPort) { _, _ in imapPassword = "" }
            DisclosureGroup("Custom IMAP server (optional)", isExpanded: $showAdvancedIMAP) {
              TextField(
                "IMAP host", text: $draft.config.imapHost, prompt: Text("imap.gmail.com")
              )
              .autocorrectionDisabled()
              TextField("IMAP port", value: $draft.config.imapPort, format: .number)
            }
          }
        }
      }

      if draft.requiresGoogleOAuth {
        Section(
          draft.usesIMAPForMessages ? "Google Contacts sign-in" : "Google sign-in"
        ) {
          if draft.usesIMAPForMessages {
            Text(
              "IMAP handles mail. To update Google Contacts, sign in separately or turn off contact enrichment above."
            )
            .font(.callout)
            .foregroundStyle(.secondary)
          }
          Link(
            "How to set up Google sign-in",
            destination: URL(
              string:
                "https://github.com/tvanroo/imsg-relay/blob/main/docs/OAUTH_SETUP.md")!)
          Toggle(
            "Use the same sign-in setup as my primary account", isOn: $draft.reusePrimaryClient
          )
          .disabled(!draft.reusePrimaryClient && vm.config.oauthClientID.isEmpty)
          .onChange(of: draft.reusePrimaryClient) { _, _ in
            secret = ""
            draft.config.oauthClientID = ""
          }
          if !draft.reusePrimaryClient {
            TextField(
              "Desktop client ID", text: $draft.config.oauthClientID,
              prompt: Text("…apps.googleusercontent.com"))
            SecureField(
              "Client secret", text: $secret, prompt: Text("If required by your OAuth client"))
          }
          if draft.config.accountType == .personal && !draft.usesIMAPForMessages {
            Text(
              """
              Personal Gmail with Gmail API needs an external OAuth client. \
              Switch to IMAP + App Password above to skip Google Cloud setup.
              """
            )
            .font(.callout).foregroundStyle(.secondary)
          }
          if original != nil && vm.googleConnected.contains(draft.id) {
            Toggle("Sign in again", isOn: $reconnect)
              .disabled(!reconnect && needsSignIn)
          }
        }
      }
    }
  }

  private func footer(_ scroll: ScrollViewProxy) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      if vm.googleBusy {
        HStack {
          ProgressView().controlSize(.small)
          Text("Completing setup…")
        }
      } else {
        if let error = vm.googleError {
          Label(error, systemImage: "exclamationmark.triangle")
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
        }
        if let problem = validationMessage {
          Label(problem, systemImage: "info.circle")
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      HStack {
        if draft.hasMessages && draft.config.needsChatSelection {
          Button("Choose chats") {
            showChatFilters = true
            scroll.scrollTo("chat-options", anchor: .top)
          }.disabled(vm.googleBusy || checkingIMAP)
        }
        Spacer()
        Button(vm.googleBusy ? "Cancel sign-in" : "Cancel") {
          signInTask?.cancel()
          if !vm.googleBusy { dismiss() }
        }
        .keyboardShortcut(.cancelAction)
        .disabled(vm.googleBusy && signInTask == nil)
        Button(
          !needsSignIn
            ? "Save"
            : (draft.requiresGoogleOAuth ? "Sign in with Google…" : "Verify IMAP & Save")
        ) {
          let account = prepared
          let authorize = needsSignIn
          let passwordToSave = imapPassword
          signInTask = Task {
            defer { signInTask = nil }
            let saved = await vm.saveGoogleDestination(
              account,
              secret: account.reusePrimaryClient ? "" : secret,
              imapAppPassword: passwordToSave,
              authorize: authorize
            )
            secret = ""
            imapPassword = ""
            if saved { dismiss() }
          }
        }
        .buttonStyle(.borderedProminent)
        .disabled(vm.googleBusy || checkingIMAP || vm.isAuthenticating || validationMessage != nil)
      }
    }
    .padding(16)
  }
}

private struct GoogleChatSelection: View {
  @ObservedObject var vm: RelayViewModel
  @Binding var config: RelayConfig
  @Binding var expanded: Bool
  @State private var identifier = ""

  private var allowlist: Bool { config.filterMode == .allowlist }
  private var selection: Binding<[String]> {
    allowlist ? $config.includedChatIdentifiers : $config.excludedChatIdentifiers
  }

  private func add(_ value: String) {
    let id = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !id.isEmpty, !selection.wrappedValue.contains(id) else { return }
    selection.wrappedValue.append(id)
  }

  var body: some View {
    Section("Conversations") {
      LabeledContent(
        "Scope",
        value: allowlist
          ? "Only selected chats"
          : (config.hasChatFilters ? "All Messages with exclusions" : "All Messages")
      )
      .id("chat-options")
      DisclosureGroup("Advanced conversation filters", isExpanded: $expanded) {
        Picker("Chats", selection: $config.filterMode) {
          Text("All Messages").tag(RelayFilterMode.denylist)
          Text("Only selected chats").tag(RelayFilterMode.allowlist)
        }
        if config.needsChatSelection {
          Label("Choose at least one chat before saving.", systemImage: "info.circle")
            .foregroundStyle(.orange)
        } else if !allowlist {
          Text("Exclude individual conversations below. Other conversations stay included.")
            .foregroundStyle(.secondary)
        }
        if vm.recentChats.isEmpty {
          Text(
            "Refresh chats or enter a chat identifier. If chats stay empty, check Full Disk Access for Mac Relay."
          )
          .font(.callout).foregroundStyle(.secondary)
        }
        Menu(allowlist ? "Include a recent chat" : "Exclude a recent chat") {
          ForEach(vm.recentChats, id: \.id) { chat in
            Button("\(chat.name) · \(chat.identifier)") { add(chat.identifier) }
              .disabled(chat.identifier.isEmpty || selection.wrappedValue.contains(chat.identifier))
          }
        }
        .disabled(vm.recentChats.isEmpty)
        HStack {
          TextField("Chat identifier", text: $identifier)
          Button("Add") {
            add(identifier)
            identifier = ""
          }
          .disabled(identifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
          Button("Refresh chats") { Task { await vm.loadRecentChats() } }
        }
        ForEach(selection.wrappedValue, id: \.self) { id in
          HStack {
            Text(id).textSelection(.enabled)
            Spacer()
            Button("Remove") { selection.wrappedValue.removeAll { $0 == id } }
              .buttonStyle(.borderless)
          }
        }
      }
    }
    Section("Message content") {
      Toggle(
        "Filter likely verification codes and short codes", isOn: $config.excludeOTPAndShortCodes)
      Toggle("Include images", isOn: $config.relayImages)
      Toggle("Include other files", isOn: $config.relayOtherAttachments)
      Text(
        "Message copies can include participant names and addresses from Contacts, even with enrichment off."
      )
      .font(.callout).foregroundStyle(.secondary)
    }
  }
}
