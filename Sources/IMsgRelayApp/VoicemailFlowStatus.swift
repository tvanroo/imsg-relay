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
