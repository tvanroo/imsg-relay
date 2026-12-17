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

      RelayCard {
        GoogleSyncControl(vm: vm)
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
              Text(
                vm.isSignedIn
                  ? (vm.multiConfig.messagesGmailEnabled ? vm.statusMessage : GoogleSync.offBadge)
                  : "Sign in on the Primary tab"
              )
              .foregroundStyle(.secondary)
            }
            Spacer()
            RelayPill(text: "Primary", tint: .blue)
          }
          if vm.isSignedIn {
            Text(vm.config.sourceSummary)
          }
          VoicemailGmailSettings(vm: vm, account: nil)
          Text(
            "The Primary, Gmail, Filters, Attachments, Contacts and Backfill tabs apply to this account only."
          )
          .font(.callout)
          .foregroundStyle(.secondary)
        }

        if vm.googleDestinations.isEmpty {
          RelayCard(title: "Add another inbox", systemImage: "envelope.badge") {
            Text(
              "New inboxes start with All Messages. Use Advanced conversation filters to exclude chats or select just your own."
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
          text: GoogleSync.accountBadge(
            connected: connected, enabled: account.isEnabled,
            syncing: vm.multiConfig.messagesGmailEnabled),
          tint: !connected
            ? .orange
            : account.isEnabled && vm.multiConfig.messagesGmailEnabled ? .green : .secondary
        )
        .fixedSize()
      }
      let selection = VoicemailGmailController.shared.selection(for: account)
      Text(selection.googleSourceSummary)
      if selection.hasVoicemail && account.isEnabled {
        VoicemailGmailSettings(vm: vm, account: account)
      }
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

  static let contactNotice =
    "Mac Relay checks participants in up to 250 recent chats, including older conversations. "
    + "Message filters don’t limit which contacts it can update in Google."

  private func confirmation(_ selection: AccountAction) -> Alert {
    switch selection {
    case .enable(let account):
      let messages = account.hasMessages ? "\(account.config.chatReview)\n\n\(messageNotice)" : ""
      let contacts = account.hasContacts ? "\n\n\(Self.contactNotice)" : ""
      return Alert(
        title: Text("Enable delivery to \(account.config.userEmail)?"),
        message: Text(
          VoicemailGmailController.shared.selection(for: account).googleSourceSummary + messages
            + contacts),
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

extension GoogleDestination {
  fileprivate var googleSourceSummary: String {
    guard hasVoicemail else { return config.sourceSummary }
    let prefix = hasMessages || hasContacts ? config.sourceSummary + " · " : ""
    return prefix + "Voicemail label “\(config.voicemailLabel)”"
  }
}

private let messageNotice =
  "The first time you enable this relay, only new messages are copied. "
  + "When you resume, Mac Relay uses your current filters to copy messages you missed while it was off."

extension RelayConfig {
  mutating func beginMessageSetup() {
    if accountType == .personal { gmailTransport = .imapAppPassword }
    setMessagesEnabled(true)
    filterMode = .denylist
  }

  var hasChatFilters: Bool {
    filterMode == .allowlist || !excludedChatIdentifiers.isEmpty || !excludedHandles.isEmpty
  }

  var needsChatSelection: Bool {
    filterMode == .allowlist
      && !(includedHandles + includedChatIdentifiers).contains {
        !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      }
  }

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
      sources.append("Messages label “\(rootLabel)”")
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
