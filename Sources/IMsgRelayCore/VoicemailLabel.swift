import Foundation

extension RelayConfig {
  public var voicemailLabelIssue: String? {
    Self.voicemailLabelIssue(voicemailLabel, messages: hasMessageSource ? rootLabel : nil)
  }

  public static func voicemailLabelIssue(_ value: String, messages: String? = nil) -> String? {
    let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty, name == value, name.rangeOfCharacter(from: .controlCharacters) == nil,
      !name.split(separator: "/", omittingEmptySubsequences: false).contains(where: {
        $0.trimmingCharacters(in: .whitespaces).isEmpty
      })
    else { return "Enter a voicemail label without empty sections or line breaks." }
    if let messages,
      name.caseInsensitiveCompare(messages.trimmingCharacters(in: .whitespacesAndNewlines))
        == .orderedSame
    {
      return "Choose a different label for voicemail and Messages."
    }
    let reserved = [
      "inbox", "all mail", "archive", "sent", "sent mail", "draft", "drafts", "trash", "spam",
      "unread", "starred", "important", "chats", "snoozed", "scheduled", "[gmail]", "[google mail]",
    ]
    if reserved.contains(name.lowercased()) || name.lowercased().hasPrefix("[gmail]/")
      || name.lowercased().hasPrefix("[google mail]/")
    {
      return "Choose a custom voicemail label instead of a built-in Gmail folder."
    }
    return nil
  }
}
