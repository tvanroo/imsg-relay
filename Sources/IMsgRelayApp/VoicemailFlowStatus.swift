import Foundation
import IMsgRelayCore
import RelayCore
import RelayReadModel

/// A flow can be enabled while delivery is waiting for the owner.
struct VoicemailFlowStatus: Equatable {
  let badge: String
  var guidance: String?
  var opensRoutes = false

  static func copySummary(sent: Int, pending: Int, partial: Bool) -> String {
    guard partial else { return "\(sent) sent · \(pending) pending" }
    return pending == 0 ? "\(sent) sent" : "\(sent) sent · \(pending) pending in this batch"
  }

  static func transcriptOnlySummary(_ withheld: Int) -> String? {
    guard withheld > 0 else { return nil }
    let count = withheld == 1 ? "1 sent copy has" : "\(withheld) sent copies have"
    return "\(count) transcripts only. Audio was skipped, unavailable or excluded for privacy."
  }

  static func historySummary(count: Int, waiting: Int, bytes: Int64, reviewAudio: Bool) -> String {
    guard count > 0 else { return "No earlier voicemails to copy in this batch." }
    let ready = count - waiting
    var parts = [count == 1 ? "1 earlier voicemail" : "\(count) earlier voicemails"]
    if ready > 0 {
      let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
      parts.append("\(ready) ready (about \(size))")
    }
    parts.append(reviewAudio ? "Review eligible recordings" : "Transcripts only")
    if waiting > 0 {
      parts.append(
        "\(waiting) waiting for a transcript. Approval includes these copies when ready.")
    }
    return parts.joined(separator: " · ")
  }

  static func resolve(
    restrictions: [CopyBlocker], blocker: String?, issue: String?, starting: Bool,
    uncertain: Bool, review: Bool, pending: Int, partial: Bool = false
  ) -> Self {
    if !restrictions.isEmpty {
      return restrictions == [.paused]
        ? Self(badge: "Paused", guidance: "Open Routes to resume voicemail.", opensRoutes: true)
        : Self(
          badge: "Blocked", guidance: "Open Routes to review voicemail permissions.",
          opensRoutes: true)
    }
    if let blocker {
      return Self(badge: "Paused", guidance: blocker)
    }
    if let issue {
      return Self(badge: "Check setup", guidance: issue)
    }
    if starting {
      return Self(badge: "Starting")
    }
    if uncertain {
      return Self(
        badge: "Check Gmail",
        guidance: "Check Gmail for the copy before retrying.")
    }
    if review {
      return Self(
        badge: "Review",
        guidance: "Choose whether to include the recording.")
    }
    if partial {
      return Self(badge: pending > 0 ? "Pending" : "Enabled")
    }
    return Self(badge: pending > 0 ? "\(pending) pending" : "Enabled")
  }
}

extension VoicemailGmailController {
  func flowStatus(_ target: Target, vm: RelayViewModel) -> VoicemailFlowStatus? {
    let consent = consent(target)
    if let account = target.account {
      guard account.hasVoicemail && (account.sendVoicemail || consent != nil) else { return nil }
    } else if consent == nil {
      return nil
    }
    let route = CopyRoute(from: .voicemail, to: .google(target.id))
    let result = progress[target.key]
    return .resolve(
      restrictions: vm.multiConfig.routePolicy.blockers(for: route), blocker: target.blocker(vm),
      issue: issues[target.key], starting: consent == nil || consent?.needsSetup == true,
      uncertain: result?.uncertainReference != nil, review: result?.needsReview != nil,
      pending: result?.pending ?? 0, partial: result?.isPartial == true)
  }
}

extension RelayConfig {
  // Voicemail uses Gmail's default endpoint. A custom server may still handle Messages.
  func voicemailTransportIssue(primary: Bool) -> String? {
    if primary {
      return gmailTransport == .gmailAPI ? nil : "Configure OAuth for the primary account."
    }
    if gmailTransport == .imapAppPassword,
      imapHost.lowercased() != IMAPGmailClient.defaultGmailHost
        || imapPort != IMAPGmailClient.defaultIMAPPort
    {
      return "Use imap.gmail.com on port 993 to copy voicemail."
    }
    return nil
  }
}

extension GoogleDestination {
  /// Pass the previously selected sources. Legacy permission alone is not a selection.
  func voicemailEditIssue(previousSelection previous: GoogleDestination?) -> String? {
    guard hasVoicemail else { return nil }
    if let issue = config.voicemailLabelIssue { return issue }
    guard config.voicemailTransportIssue(primary: false) != nil else { return nil }
    // Keep an already blocked flow editable without forcing an unrelated change
    // to the Messages server. The delivery check still prevents voicemail uploads.
    if let previous, previous.hasVoicemail, previous.usesIMAPForMessages,
      matchesIMAPServer(of: previous), config.voicemailLabel == previous.config.voicemailLabel
    {
      return nil
    }
    return
      "To copy voicemail, use imap.gmail.com on port 993 or Google OAuth. To keep a custom server, turn off Voicemail."
  }
}

/// A confirmation belongs to a single outstanding delivery, even when the
/// scheduler refreshes the account while the alert is open.
struct VoicemailRetryConfirmation: Identifiable, Equatable {
  let id = UUID()
  let targetKey: String
  let revision: UUID
  let reference: String

  func matches(key: String, revision: UUID?, reference: String?) -> Bool {
    targetKey == key && self.revision == revision && self.reference == reference
  }
}

enum VoicemailReviewAction: Equatable {
  case preview, approve, resolve, listen, decide

  var recovery: String {
    switch self {
    case .preview:
      "Couldn’t load this batch. Check Phone access, then request the preview again."
    case .approve:
      "Couldn’t queue this batch. Try copying it again or cancel and request a new preview."
    case .resolve:
      "Couldn’t save your choice. Check Gmail again before deciding whether to retry."
    case .listen:
      "Can’t play this recording. Check it in Phone or choose Copy transcripts only."
    case .decide:
      "Couldn’t save your choice. Review the recording again or choose Copy transcripts only."
    }
  }
}
