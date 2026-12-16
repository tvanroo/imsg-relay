import Foundation
import IMsgCore
import IMsgRelayCore
import SwiftUI

struct GoogleAccountsView: View {
  @ObservedObject var vm: RelayViewModel
  var focusedID: String? = nil
  @State private var query = ""
  @State private var editing: GoogleDestination?
  @State private var action: AccountAction?

  private var busy: Bool { vm.googleBusy || vm.isAuthenticating || vm.changingGoogleSwitch }

  private var filtered: [GoogleDestination] {
    if let focusedID { return vm.googleDestinations.filter { $0.id.uuidString == focusedID } }
    let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
    return vm.googleDestinations.filter {
      term.isEmpty || $0.name.localizedCaseInsensitiveContains(term)
        || $0.config.userEmail.localizedCaseInsensitiveContains(term)
    }
  }

  var body: some View {
    RelayPageContainer {
      RelayPageHeader(
        title: "Google accounts",
        subtitle: "Choose what each account receives. New accounts stay off until you enable them."
      ) {
        Button {
          query = ""
          edit(GoogleDestination())
        } label: {
          Label("Add account", systemImage: "plus")
        }
        .buttonStyle(.borderedProminent)
        .disabled(busy)
      }

      if !vm.multiConfig.messagesGmailEnabled {
        Label(
          "All Google routes are off. Turn on Messages Relay in Overview to resume enabled accounts and copy missed messages.",
          systemImage: "pause.circle"
        )
        .foregroundStyle(.orange)
      }

      if let error = vm.googleError, editing == nil {
        HStack {
          Label(error, systemImage: "exclamationmark.triangle")
            .foregroundStyle(.orange)
          Spacer()
          Button("Dismiss") { vm.googleError = nil }
        }
      }

      if focusedID != nil {
        if let account = filtered.first {
          accountCard(account)
        } else {
          Text("This account was removed.")
        }
      } else {
        RelayCard {
          HStack {
            RelayIconBadge(systemImage: "person.crop.circle", tint: .blue)
            VStack(alignment: .leading, spacing: 3) {
              Text(vm.config.userEmail.isEmpty ? "Primary account" : vm.config.userEmail)
                .font(.headline)
                .textSelection(.enabled)
              Text(vm.isSignedIn ? vm.statusMessage : "Sign in on the Primary tab")
                .foregroundStyle(.secondary)
            }
            Spacer()
            RelayPill(text: "Primary", tint: .blue)
          }
          if vm.isSignedIn {
            Text(vm.config.sourceSummary)
          }
          Text(
            "The Primary, Gmail, Filters, Attachments, Contacts and Backfill tabs apply to this account only."
          )
          .font(.callout)
          .foregroundStyle(.secondary)
        }

        if vm.googleDestinations.isEmpty {
          RelayCard(title: "Add another inbox", systemImage: "envelope.badge") {
            Text(
              "Keep work and personal copies separate. For a test, choose Messages and select just your own chat."
            )
            Text("Each account has its own sign-in, Gmail label and delivery history.")
              .foregroundStyle(.secondary)
          }
        } else {
          HStack {
            Text("Additional accounts").font(.headline)
            if vm.googleBusy { ProgressView().controlSize(.small) }
            Spacer()
            TextField("Search by name or email", text: $query)
              .textFieldStyle(.roundedBorder)
              .frame(maxWidth: 230)
          }
          if filtered.isEmpty {
            Button("No matches. Clear search") { query = "" }
              .buttonStyle(.link)
          }
          LazyVStack(spacing: 12) {
            ForEach(filtered) { account in
              accountCard(account)
            }
          }
        }
      }
    }
    .sheet(item: $editing) { account in
      GoogleAccountEditor(vm: vm, account: account)
    }
    .alert(item: $action) { selection in
      confirmation(selection)
    }
  }

  private func edit(_ account: GoogleDestination) {
    vm.googleError = nil
    editing = account
  }

  private func accountCard(_ account: GoogleDestination) -> some View {
    let connected = vm.googleConnected.contains(account.id)
    let email = account.config.userEmail
    return RelayCard {
      HStack {
        RelayIconBadge(systemImage: "envelope", tint: .teal)
        VStack(alignment: .leading, spacing: 3) {
          if !account.name.isEmpty { Text(account.name).font(.headline) }
          Text(email)
            .font(account.name.isEmpty ? .headline : .body)
            .textSelection(.enabled)
        }
        Spacer()
        RelayPill(
          text: !connected ? "Sign in required" : account.isEnabled ? "Enabled" : "Off",
          tint: !connected ? .orange : account.isEnabled ? .green : .secondary)
      }
      Text(account.config.sourceSummary)
      if let status = vm.googleStatuses[account.id], status != "Off" {
        Text(status).font(.callout).foregroundStyle(.secondary)
      }
      Divider()
      HStack {
        Button("Remove…", role: .destructive) { action = .remove(account) }
        Spacer()
        Button(connected ? "Edit…" : "Reconnect…") { edit(account) }
        if account.isEnabled {
          Button("Turn off") {
            Task { await vm.setGoogleEnabled(account, enabled: false) }
          }
        } else if connected {
          Button("Enable…") { action = .enable(account) }
            .buttonStyle(.borderedProminent)
            .disabled(!vm.multiConfig.messagesGmailEnabled)
        }
      }
      .disabled(busy)
    }
  }

  private enum AccountAction: Identifiable {
    case enable(GoogleDestination)
    case remove(GoogleDestination)

    var id: UUID {
      switch self {
      case .enable(let account), .remove(let account): return account.id
      }
    }
  }

  private func confirmation(_ selection: AccountAction) -> Alert {
    switch selection {
    case .enable(let account):
      let messages = account.hasMessages ? "\(account.config.chatReview)\n\n\(messageNotice)" : ""
      let contacts = account.hasContacts ? "\n\n\(contactNotice)" : ""
      return Alert(
        title: Text("Enable delivery to \(account.config.userEmail)?"),
        message: Text(account.config.sourceSummary + messages + contacts),
        primaryButton: .default(Text("Enable")) {
          Task { await vm.setGoogleEnabled(account, enabled: true) }
        },
        secondaryButton: .cancel())
    case .remove(let account):
      return Alert(
        title: Text("Remove \(account.config.userEmail)?"),
        message: Text(
          "This stops all routes to this account and removes its sign-in from Mac Relay. "
            + "Existing messages and contacts in Google stay in place. Other accounts keep their settings."
        ),
        primaryButton: .destructive(Text("Remove")) {
          Task { await vm.removeGoogleDestination(account) }
        },
        secondaryButton: .cancel())
    }
  }
}

private let messageNotice =
  "The first time you enable this relay, only new messages are copied. "
  + "When you resume, Mac Relay uses your current filters to copy messages you missed while it was off."

private let contactNotice =
  "Mac Relay checks participants in up to 250 recent chats, including older conversations. "
  + "Message filters don’t limit which contacts it can update in Google."

extension RelayConfig {
  fileprivate var chatReview: String {
    let chats = filterMode == .allowlist ? includedChatIdentifiers : excludedChatIdentifiers
    guard !chats.isEmpty else { return "" }
    let label = filterMode == .allowlist ? "Include only" : "Exclude"
    let more = chats.count > 3 ? " and \(chats.count - 3) more" : ""
    return "\n\n\(label) \(chats.prefix(3).joined(separator: ", "))\(more)."
  }

  var sourceSummary: String {
    var sources: [String] = []
    if relayIMessages && relaySMS && !hasLimitedTextSelection {
      sources.append("Messages")
    } else {
      if relayIMessages { sources.append("iMessage") }
      if relaySMS { sources.append("SMS") }
    }
    if !sources.isEmpty {
      let count = includedChatIdentifiers.count
      if filterMode == .allowlist {
        let chats = count == 1 ? "1 selected chat" : "\(count) selected chats"
        sources.append(includedHandles.isEmpty ? chats : "Selected chats or people")
      } else {
        sources.append(
          excludedChatIdentifiers.isEmpty && excludedHandles.isEmpty
            ? "All chats" : "Chats with exclusions")
      }
      if relayImages { sources.append("Images") }
      if relayOtherAttachments { sources.append("Other files") }
      sources.append("Gmail label “\(rootLabel)”")
    }
    if enableContactEnrichmentSync {
      sources.append(enableTwoWayContactSync ? "Two-way contacts" : "Apple → Google Contacts")
      if !enableTwoWayContactSync {
        sources.append(
          updateExistingContactsOnly ? "Update existing contacts" : "Create and update contacts")
      }
    }
    return sources.isEmpty ? "No sources selected" : sources.joined(separator: " · ")
  }
}

private struct GoogleAccountEditor: View {
  @ObservedObject var vm: RelayViewModel
  @Environment(\.dismiss) private var dismiss
  private let original: GoogleDestination?
  @State private var draft: GoogleDestination
  @State private var secret = ""
  @State private var imapPassword = ""
  @State private var showAdvancedIMAP = false
  @State private var reconnect = false
  @State private var signInTask: Task<Void, Never>?

  init(vm: RelayViewModel, account: GoogleDestination) {
    self.vm = vm
    let existing = vm.googleDestinations.first { $0.id == account.id }
    original = existing
    var initial = account
    if existing == nil && initial.config.accountType == .personal {
      initial.config.gmailTransport = .imapAppPassword
      initial.config.setMessagesEnabled(true)
    }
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
      || clientID != original.config.oauthClientID || draft.hasMessages != original.hasMessages
      || draft.hasContacts != original.hasContacts
  }

  private var prepared: GoogleDestination {
    var account = draft
    account.name = account.name.trimmingCharacters(in: .whitespacesAndNewlines)
    account.config.userEmail = account.config.userEmail.trimmingCharacters(
      in: .whitespacesAndNewlines)
    account.config.oauthClientID = clientID
    account.config.rootLabel = account.config.rootLabel.trimmingCharacters(
      in: .whitespacesAndNewlines)
    account.isEnabled = false
    return account
  }

  private var validationMessage: String? {
    // Check the policy as it would run, before opening the browser. Saving does not activate it.
    var candidate = prepared
    candidate.isEnabled = true
    let others = vm.googleDestinations.filter { $0.id != candidate.id }
    do {
      try GoogleDestinationsStore.validate(others + [candidate], primaryEmail: vm.config.userEmail)
      if candidate.usesIMAPForMessages
        && IMAPGmailClient.normalizeAppPassword(imapPassword).isEmpty
        && !vm.hasSavedIMAPPassword(for: candidate)
      {
        return "Enter your 16-character Google App Password (or IMAP password)."
      }
      return nil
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
          Text("Enable this account separately after you save.")
            .foregroundStyle(.secondary)
        }
        Spacer()
      }
      .padding(18)
      Divider()
      Form {
        accountFields
        Section("Sources") {
          MessagesSourceControl(config: $draft.config)
          if draft.hasMessages {
            TextField("Gmail label", text: $draft.config.rootLabel)
            Text(messageNotice)
              .font(.callout).foregroundStyle(.secondary)
          }
        }
        if draft.hasMessages {
          GoogleChatSelection(vm: vm, config: $draft.config)
        }
        Section("Contact enrichment") {
          Toggle(
            "Apple Contacts → Google Contacts", isOn: $draft.config.enableContactEnrichmentSync)
          if draft.hasContacts {
            Toggle(
              "Update existing Google contacts only", isOn: $draft.config.updateExistingContactsOnly
            )
            Label(contactNotice, systemImage: "exclamationmark.triangle")
              .foregroundStyle(.orange)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        authenticationFields
      }
      .formStyle(.grouped)
      .disabled(vm.googleBusy)
      .onChange(of: draft) { _, _ in vm.googleError = nil }
      Divider()
      footer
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
      if draft.hasMessages {
        Section("Mail delivery method") {
          Picker("Delivery", selection: $draft.config.gmailTransport) {
            Text("IMAP + App Password (No Google Cloud)").tag(GmailTransportMode.imapAppPassword)
            Text("Google OAuth (Gmail API)").tag(GmailTransportMode.gmailAPI)
          }

          if draft.usesIMAPForMessages {
            SecureField(
              "App password",
              text: $imapPassword,
              prompt: Text(
                vm.hasSavedIMAPPassword(for: prepared)
                  ? "Saved in Keychain (enter to replace)"
                  : "16-character Google App Password"
              )
            )
            Link(
              "Create a Google App Password →",
              destination: URL(string: "https://myaccount.google.com/apppasswords")!
            )
            Text(
              "Archives messages directly into your Gmail labels over TLS IMAP (imap.gmail.com:993). No Google Cloud project, no OAuth verification, and no 7-day token expiry. Requires 2-Step Verification on your Google account."
            )
            .font(.callout)
            .foregroundStyle(.secondary)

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
          draft.usesIMAPForMessages ? "Google Contacts sign-in (non-restricted)" : "Google sign-in"
        ) {
          if draft.usesIMAPForMessages {
            Text(
              "Because messages are delivered via IMAP, Google sign-in here only requests non-restricted Google Contacts access (no Gmail API scopes)."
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
              "Personal Gmail with Gmail API needs an external OAuth client. Switch to IMAP + App Password above to skip Google Cloud setup."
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

  private var footer: some View {
    VStack(alignment: .leading, spacing: 10) {
      if vm.googleBusy {
        HStack {
          ProgressView().controlSize(.small)
          Text("Completing setup…")
        }
      } else if let problem = vm.googleError ?? validationMessage {
        Label(problem, systemImage: "info.circle")
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      } else {
        Text(prepared.config.sourceSummary)
          .font(.callout)
      }
      HStack {
        if original?.isEnabled == true {
          Text("Saving turns this account off.").foregroundStyle(.orange)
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
        .disabled(vm.googleBusy || vm.isAuthenticating || validationMessage != nil)
      }
    }
    .padding(16)
  }
}

private struct GoogleChatSelection: View {
  @ObservedObject var vm: RelayViewModel
  @Binding var config: RelayConfig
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
    Section("Which conversations?") {
      Picker("Chats", selection: $config.filterMode) {
        Text("Only selected chats").tag(RelayFilterMode.allowlist)
        Text("All except selected chats").tag(RelayFilterMode.denylist)
      }
      if !allowlist && selection.wrappedValue.isEmpty {
        Text("All conversations in Messages will be included.").foregroundStyle(.orange)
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
