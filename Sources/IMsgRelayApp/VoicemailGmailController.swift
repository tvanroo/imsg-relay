import CryptoKit
import Foundation
import IMsgRelayCore
import RelayCore
import RelayReadModel
import SwiftUI

/// Only the app scheduler owns these jobs. No MCP entry point holds the delivery capability.
@MainActor
final class VoicemailGmailController: ObservableObject {
  static let shared = VoicemailGmailController()
  private let defaults: UserDefaults
  private var archives = [String: VoicemailGmailArchive]()
  private var running = Set<String>()
  @Published private(set) var progress = [String: VoicemailCopyProgress]()
  @Published private(set) var issues = [String: String]()
  private var scheduler: Task<Void, Never>?

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
  }

  struct Target: Sendable {
    let account: GoogleDestination?
    let config: RelayConfig
    var id: String { account?.id.uuidString ?? "primary" }
    var email: String { config.userEmail }
    var mailbox: String { GoogleDestinationsStore.mailboxKey(email) }
    var key: String {
      let digest = SHA256.hash(data: Data(mailbox.utf8)).map { String(format: "%02x", $0) }.joined()
      return "VoicemailGmail.\(id).\(digest)"
    }

    @MainActor
    func blocker(_ vm: RelayViewModel) -> String? {
      guard !email.isEmpty else { return "Sign in to Google first." }
      guard vm.multiConfig.messagesGmailEnabled, !vm.googleStopping else {
        return "Turn on Messages Relay in Overview to resume Google routes."
      }
      guard vm.multiConfig.routePolicy.permits(from: .voicemail, to: .google(id)) else {
        return "Review Voicemail permissions and pauses in Configure routes."
      }
      if let issue = config.voicemailLabelIssue { return issue }
      guard !config.dryRun else { return "Turn off dry run to copy voicemail." }
      if let account {
        guard account.hasVoicemail, vm.googleDestinations.contains(account), account.isEnabled,
          !UserDefaults.standard.bool(forKey: "GooglePausePending." + id)
        else { return "Enable this account and allow voicemail copies." }
        guard vm.googleConnected.contains(account.id) else {
          return "Reconnect this Google account."
        }
        if account.usesIMAPForMessages,
          config.imapHost.lowercased() != IMAPGmailClient.defaultGmailHost
            || config.imapPort != IMAPGmailClient.defaultIMAPPort
        {
          return "Choose Gmail’s IMAP server on port 993 to archive voicemail."
        }
      } else {
        guard vm.isSignedIn, vm.config == config else { return "Sign in to the primary account." }
        guard config.gmailTransport == .gmailAPI else {
          return "Configure OAuth for the primary account."
        }
      }
      return nil
    }

    @MainActor
    func transport(_ vm: RelayViewModel) -> VoicemailGmailArchive.Transport {
      if let account, account.usesIMAPForMessages {
        return { check in
          IMAPGmailClient(
            email: email, credentialStore: IMAPCredentialStore(namespace: account.keychainService),
            markAsRead: config.markAsRead, beforeInsert: check)
        }
      }
      let oauth = account.map { vm.googleClient(for: $0) } ?? GoogleOAuthClient()
      return { check in
        LiveGmailClient(
          oauth: oauth, session: URLSession(configuration: .ephemeral),
          expectedMailbox: email, beforeInsert: check)
      }
    }
  }

  func start(vm: RelayViewModel) {
    guard scheduler == nil else { return }
    scheduler = Task { [weak vm] in
      while !Task.isCancelled {
        if let vm {
          let targets =
            [Target(account: nil, config: vm.config)]
            + vm.googleDestinations.filter(\.hasVoicemail).map {
              Target(account: $0, config: $0.config)
            }
          for target in targets {
            if let account = target.account,
              account.sendVoicemail && account.isEnabled && !vm.googleBusy
            {
              select(target)
            }
            guard consent(target) != nil else { continue }
            Task { await self.refresh(target, vm: vm) }
          }
        }
        try? await Task.sleep(for: .seconds(60))
      }
    }
  }

  func selection(for account: GoogleDestination) -> GoogleDestination {
    var shown = account
    shown.hasVoicemail =
      account.hasVoicemail
      && (account.sendVoicemail
        || isEnabled(email: account.config.userEmail, accountID: account.id.uuidString))
    return shown
  }

  func activate(_ account: GoogleDestination, vm: RelayViewModel) {
    guard account.isEnabled, account.hasVoicemail, vm.googleDestinations.contains(account) else {
      return
    }
    let target = Target(account: account, config: account.config)
    if account.sendVoicemail { select(target) }
    Task { await refresh(target, vm: vm) }
  }

  func isEnabled(email: String, accountID: String) -> Bool {
    let digest = SHA256.hash(data: Data(GoogleDestinationsStore.mailboxKey(email).utf8))
      .map { String(format: "%02x", $0) }.joined()
    return read("VoicemailGmail.\(accountID).\(digest)") != nil
  }

  private func read(_ key: String) -> VoicemailCopyConsent? {
    guard let data = defaults.data(forKey: key) else { return nil }
    return try? JSONDecoder().decode(VoicemailCopyConsent.self, from: data)
  }

  func consent(_ target: Target) -> VoicemailCopyConsent? { read(target.key) }

  func archive(_ target: Target, creating: Bool = false) async throws -> VoicemailGmailArchive {
    let mailbox = target.mailbox
    if let found = archives[mailbox] { return found }
    let opened = try await Task.detached(priority: .utility) {
      try VoicemailGmailArchive.open(email: target.email, creating: creating)
    }.value
    if let found = archives[mailbox] { return found }
    archives[mailbox] = opened
    return opened
  }

  // Only an explicit switch or a confirmed account activation may create consent.
  // Recording intent first means a locked Mac can retry without losing the start date.
  func select(_ target: Target) {
    guard consent(target) == nil else { return }
    save(VoicemailCopyConsent(reviewAudio: false, needsSetup: true), target)
  }

  private func save(_ value: VoicemailCopyConsent, _ target: Target) {
    do {
      let data = try JSONEncoder().encode(value)
      defaults.set(data, forKey: target.key)
      issues[target.key] = nil
    } catch {
      issues[target.key] = "Couldn’t save your voicemail choice. Try again."
    }
  }

  func changeReview(_ target: Target, audio: Bool) {
    guard let current = consent(target), current.needsSetup != true, current.reviewAudio != audio
    else { return }
    save(current.reviewingAudio(audio), target)
    progress[target.key] = nil
  }

  static func recovery(_ error: Error, preparing: Bool) -> String {
    if let error = error as? VoicemailKeyError { return error.localizedDescription }
    if error is VoicemailGmailArchive.Failure {
      return "Couldn’t verify voicemail delivery history. Retrying safely."
    }
    if preparing { return "Can’t open voicemail storage. Check free space on this Mac." }
    if let error = error as? ReaderError {
      switch error {
      case .denied: return "Allow Mac Relay to read Phone data in Full Disk Access."
      case .busy: return "Phone is busy. Retrying automatically."
      default: return "Can’t read voicemail on this Mac. Check Phone setup."
      }
    }
    if error is IMAPRelayError || error is GmailClientError {
      return "Gmail couldn’t save voicemail. Check the label and account connection."
    }
    return "Voicemail delivery interrupted. Retrying automatically."
  }

  func remove(account: GoogleDestination) async throws {
    let target = Target(account: account, config: account.config)
    if consent(target) != nil { await disable(target) }
  }

  func disable(_ target: Target) async {
    let prior = consent(target)
    defaults.removeObject(forKey: target.key)
    issues[target.key] = nil
    progress[target.key] = nil
    do {
      if archives[target.mailbox] == nil, prior?.needsSetup == true { return }
      try await archive(target).cancelHistory()
    } catch {
      issues[target.key] =
        "Copying is off. Couldn’t clear the local queue. Check Keychain and storage."
    }
  }

  func recheck(_ target: Target, vm: RelayViewModel, consent: VoicemailCopyConsent)
    -> VoicemailGmailArchive.Recheck
  {
    { [weak vm] in
      await MainActor.run {
        guard let vm else { return false }
        return self.consent(target) == consent && target.blocker(vm) == nil
          && !vm.isAuthenticating && !vm.googleBusy
      }
    }
  }

  // A preference edit immediately invalidates the previous transport's recheck.
  // Drain any insert already released to Gmail before processing the latest choice.
  func refreshLatest(
    _ target: Target, perform: @MainActor (VoicemailCopyConsent) async -> Void
  ) async {
    guard running.insert(target.mailbox).inserted else { return }
    defer { running.remove(target.mailbox) }
    while !Task.isCancelled, let current = consent(target) {
      await perform(current)
      guard consent(target)?.revision != current.revision else { return }
    }
  }

  func refresh(_ target: Target, vm: RelayViewModel) async {
    await refreshLatest(target) { current in
      await reconcile(target, vm: vm, current: current)
    }
  }

  private func reconcile(
    _ target: Target, vm: RelayViewModel, current: VoicemailCopyConsent
  ) async {
    guard target.blocker(vm) == nil, !vm.googleBusy, !vm.isAuthenticating else { return }
    var consent = current
    do {
      let store = try await archive(target, creating: consent.needsSetup == true)
      guard self.consent(target) == consent, target.blocker(vm) == nil else { return }
      if consent.needsSetup == true {
        consent = consent.ready()
        save(consent, target)
        guard self.consent(target) == consent else { return }
      }
      let result = try await store.reconcile(
        consent: consent, clientID: target.config.oauthClientID,
        labelName: target.config.voicemailLabel, transport: target.transport(vm),
        allowed: recheck(target, vm: vm, consent: consent))
      guard self.consent(target) == consent else { return }
      progress[target.key] = result
      issues[target.key] = nil
    } catch {
      if self.consent(target) == consent {
        issues[target.key] = Self.recovery(error, preparing: consent.needsSetup == true)
      }
    }
  }
}
