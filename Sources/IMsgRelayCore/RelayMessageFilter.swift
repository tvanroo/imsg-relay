import Foundation
import IMsgCore

public enum FilterDecision: Sendable, Equatable {
  case allow
  case skip(reason: String)

  public var isAllowed: Bool {
    if case .allow = self { return true }
    return false
  }
}

public struct RelayMessageFilter: Sendable {
  private let normalizer: RelayPhoneNormalizer

  public init(normalizer: RelayPhoneNormalizer = RelayPhoneNormalizer()) {
    self.normalizer = normalizer
  }

  public func evaluate(
    message: Message,
    chatIdentifier: String,
    participants: [String],
    config: RelayConfig
  ) -> FilterDecision {
    // Only legacy, explicitly restricted selections depend on the transport.
    // Keep scoped-account protections for quoted text and recaps independent.
    guard config.hasMessageSource else { return .skip(reason: "service_not_selected") }
    if config.hasLimitedTextSelection {
      switch message.service.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
      case "imessage" where config.relayIMessages, "sms" where config.relaySMS:
        break
      default:
        return .skip(reason: "service_not_selected")
      }
    }

    // 1. Tapbacks / Reactions
    if message.isReaction && !config.relayTapbacks {
      return .skip(reason: "tapback_disabled")
    }

    // 2. Edits & Unsends
    if message.mutationEvent != nil && !config.relayEditsAndUnsends {
      return .skip(reason: "mutation_disabled")
    }

    // 3. Empty message with no attachments and not a mutation/reaction
    let trimmedText = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmedText.isEmpty && message.attachmentsCount == 0 && !message.isReaction
      && message.mutationEvent == nil
    {
      return .skip(reason: "empty_message")
    }

    let normalizedSender = normalizer.normalizeHandle(
      message.sender, defaultRegion: config.defaultRegion)
    let normalizedParticipants = Set(
      participants.map { normalizer.normalizeHandle($0, defaultRegion: config.defaultRegion) }
    )
    let normalizedChatID = chatIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()

    // 4. Allowlist / Denylist check
    switch config.filterMode {
    case .denylist:
      let excludedHandles = Set(
        config.excludedHandles.map {
          normalizer.normalizeHandle($0, defaultRegion: config.defaultRegion)
        }
      )
      let excludedChats = Set(
        config.excludedChatIdentifiers.map {
          $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
      )

      if !normalizedChatID.isEmpty && excludedChats.contains(normalizedChatID) {
        return .skip(reason: "excluded_chat")
      }
      if !normalizedSender.isEmpty && excludedHandles.contains(normalizedSender) {
        return .skip(reason: "excluded_sender")
      }
      // For 1:1 chats, also exclude outgoing messages sent TO an excluded handle
      if message.isFromMe && normalizedParticipants.count == 1,
        let onlyPeer = normalizedParticipants.first,
        excludedHandles.contains(onlyPeer)
      {
        return .skip(reason: "excluded_recipient")
      }

    case .allowlist:
      let includedHandles = Set(
        config.includedHandles.map {
          normalizer.normalizeHandle($0, defaultRegion: config.defaultRegion)
        }
      )
      let includedChats = Set(
        config.includedChatIdentifiers.map {
          $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
      )
      let chatAllowed = !normalizedChatID.isEmpty && includedChats.contains(normalizedChatID)
      let senderAllowed = !normalizedSender.isEmpty && includedHandles.contains(normalizedSender)
      let participantAllowed = !normalizedParticipants.isDisjoint(with: includedHandles)
      if !(chatAllowed || senderAllowed || participantAllowed) {
        return .skip(reason: "not_in_allowlist")
      }
    }

    // 5. 2FA / OTP & Short-Code Filter
    if config.excludeOTPAndShortCodes {
      if !message.isFromMe && normalizer.isShortCode(message.sender) {
        return .skip(reason: "short_code_sender")
      }
      if !message.isFromMe && Self.looksLikeOTPMessage(trimmedText) {
        return .skip(reason: "otp_code_detected")
      }
    }

    // 6. Keyword / Regex exclusions
    if !trimmedText.isEmpty {
      for rawRule in config.excludedKeywords {
        let rule = rawRule.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rule.isEmpty else { continue }
        if rule.hasPrefix("/") && rule.hasSuffix("/") && rule.count > 2 {
          let pattern = String(rule.dropFirst().dropLast())
          if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
            let range = NSRange(trimmedText.startIndex..<trimmedText.endIndex, in: trimmedText)
            if regex.firstMatch(in: trimmedText, options: [], range: range) != nil {
              return .skip(reason: "excluded_regex:\(pattern)")
            }
          }
        } else if trimmedText.localizedCaseInsensitiveContains(rule) {
          return .skip(reason: "excluded_keyword:\(rule)")
        }
      }
    }

    return .allow
  }

  public static func looksLikeOTPMessage(_ text: String) -> Bool {
    guard !text.isEmpty, text.count <= 320 else { return false }
    let lower = text.lowercased()
    let otpKeywords = [
      "verification code",
      "security code",
      "one-time",
      "one time",
      "passcode",
      "login code",
      "sign-in code",
      "sign in code",
      "auth code",
      "authentication code",
      "2fa",
      "otp",
      "confirm your",
      "don't share this code",
      "do not share this code",
      "never share this code",
    ]
    let hasKeyword = otpKeywords.contains { lower.contains($0) }
    guard hasKeyword else { return false }

    // Must contain a 4-8 digit numeric (or G-123456 style) code token
    let pattern = #"(?:^|[\s:(\-#])(?:G-)?\d{4,8}(?:$|[\s.)\-,!?;])"#
    guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
      return false
    }
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    return regex.firstMatch(in: text, options: [], range: range) != nil
  }
}
