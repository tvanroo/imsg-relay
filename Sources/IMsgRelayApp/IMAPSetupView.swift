import Foundation
import IMsgRelayCore
import SwiftUI

extension GoogleDestination {
  func matchesIMAPServer(of other: GoogleDestination) -> Bool {
    id == other.id && keychainService == other.keychainService
      && config.imapHost.lowercased() == other.config.imapHost.lowercased()
      && config.imapPort == other.config.imapPort
  }
}

enum IMAPSetup {
  static func isGoogle(_ config: RelayConfig) -> Bool {
    let host = config.imapHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return host.isEmpty || host == IMAPGmailClient.defaultGmailHost || host == "imap.googlemail.com"
  }

  static func recovery(_ error: Error, for account: GoogleDestination) -> String {
    guard let failure = error as? IMAPRelayError, case .authenticationFailed = failure else {
      return error.localizedDescription
    }
    return failure.signInGuidance(
      accountType: isGoogle(account.config) ? account.config.accountType : nil)
  }

  static func issue(account: GoogleDestination, password: String, saved: Bool) -> String? {
    let config = account.config
    let parts = config.userEmail.split(separator: "@", omittingEmptySubsequences: false)
    guard parts.count == 2, !parts.contains(""), !config.userEmail.contains(where: \.isWhitespace)
    else { return "Enter the email address for this inbox." }
    guard (1...65535).contains(config.imapPort) else { return "Check the IMAP port." }
    let value = IMAPGmailClient.normalizeAppPassword(password)
    if saved && value.isEmpty { return nil }
    if isGoogle(config) {
      guard value.count == 16, value.utf8.count == 16 else {
        return "Paste the 16-character app password from Google."
      }
    } else if value.isEmpty {
      return "Enter the password for this IMAP server."
    }
    return nil
  }
}

struct IMAPSetupView: View {
  let account: GoogleDestination
  let saved: Bool
  @Binding var password: String
  @Binding var checking: Bool
  let check: @MainActor (GoogleDestination, String) async throws -> Void
  let useOAuth: () -> Void

  @State private var result: String?
  @State private var succeeded = false
  @State private var task: Task<Void, Never>?

  private var google: Bool { IMAPSetup.isGoogle(account.config) }
  private var issue: String? {
    IMAPSetup.issue(account: account, password: password, saved: saved)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if google {
        Label("1. Check IMAP access", systemImage: "envelope")
          .font(.headline)
        if account.config.accountType == .personal {
          Text(
            "Personal Gmail has IMAP on automatically. Use the same Google account for both steps below."
          )
        } else {
          Text(
            "Ask your Workspace admin to allow IMAP and app passwords for this account. If either is restricted, use the Gmail API."
          )
        }
        Link(
          "2. Check or turn on 2-Step Verification",
          destination: URL(
            string: "https://myaccount.google.com/signinoptions/two-step-verification")!)
        Link(
          "3. Create an app password for Mac Relay",
          destination: URL(string: "https://myaccount.google.com/apppasswords")!)
        Text(
          "Paste the 16 characters below. Spaces are removed automatically. Keep your regular Google password private."
        )
      } else {
        Text(
          "Use the credentials for this IMAP server. Check that your provider allows IMAP over TLS."
        )
      }
      SecureField(
        google ? "Google app password" : "IMAP password",
        text: Binding(
          get: { password },
          set: { input in
            password =
              google ? IMAPGmailClient.normalizeAppPassword(input) : input.filter { !$0.isNewline }
          }),
        prompt: Text(
          saved
            ? "Saved in Keychain • Enter to replace"
            : (google ? "16-character app password" : "IMAP password"))
      )
      .textFieldStyle(.roundedBorder)
      .labelsHidden()
      .lineLimit(1)
      .multilineTextAlignment(.leading)
      .frame(maxWidth: .infinity)
      HStack {
        Button("Check IMAP") { runCheck() }
          .buttonStyle(.bordered)
          .disabled(checking || issue != nil)
        if checking { ProgressView().controlSize(.small) }
        if google && !password.isEmpty && issue != nil {
          Text("\(password.count) of 16 characters").foregroundStyle(.secondary)
        }
        if !checking, issue == nil, result == nil {
          Text("Checks sign-in without saving or copying mail.").foregroundStyle(.secondary)
        }
      }
      if let result {
        Label(result, systemImage: succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle")
          .foregroundStyle(succeeded ? Color.green : Color.orange)
      }
      if google {
        DisclosureGroup("Can’t create an app password?") {
          VStack(alignment: .leading, spacing: 6) {
            Text(
              "Managed accounts, Advanced Protection and security-key-only verification can restrict app passwords."
            )
            Link(
              "Google’s app password help",
              destination: URL(string: "https://support.google.com/accounts/answer/185833")!)
            Button("Use Google OAuth (Gmail API) instead", action: useOAuth)
              .buttonStyle(.link)
          }.padding(.top, 4)
        }
      }
    }
    .font(.callout)
    .fixedSize(horizontal: false, vertical: true)
    .onChange(of: password) { _, _ in resetCheck() }
    .onChange(of: account) { _, _ in resetCheck() }
    .onDisappear { resetCheck() }
  }

  private func resetCheck() {
    task?.cancel()
    task = nil
    result = nil
    checking = false
  }

  private func runCheck() {
    guard !checking, issue == nil else { return }
    checking = true
    result = nil
    task = Task { @MainActor in
      defer { if !Task.isCancelled { checking = false } }
      do {
        try await check(account, password)
        guard !Task.isCancelled else { return }
        succeeded = true
        result =
          account.hasContacts
          ? "IMAP works. Contacts still needs Google sign-in." : "IMAP works. Save when ready."
      } catch {
        guard !Task.isCancelled else { return }
        succeeded = false
        result = IMAPSetup.recovery(error, for: account)
      }
    }
  }
}
