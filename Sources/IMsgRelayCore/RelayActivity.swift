import Foundation

public struct RelayActivityEvent: Sendable, Equatable, Identifiable {
  public enum Level: String, Sendable {
    case info
    case relayed
    case skipped
    case warning
    case error
  }

  public let id: UUID
  public let timestamp: Date
  public let level: Level
  public let summary: String

  public init(
    id: UUID = UUID(),
    timestamp: Date = Date(),
    level: Level,
    summary: String
  ) {
    self.id = id
    self.timestamp = timestamp
    self.level = level
    self.summary = summary
  }
}

public struct BackfillProgress: Sendable, Equatable {
  public let scannedMessages: Int
  public let relayedEmails: Int
  public let skippedMessages: Int
  public let currentChatName: String
}

public enum RelaySourceError: LocalizedError {
  case messagesDisabled, contactsDisabled, inactive, contactsBusy, ambiguousChat

  public var errorDescription: String? {
    switch self {
    case .messagesDisabled: return "Turn on Messages for this Google account first."
    case .contactsDisabled: return "Contact enrichment is off for this Google account."
    case .inactive: return "Resume this relay before starting a transfer."
    case .contactsBusy: return "A contact sync is already running for this Google account."
    case .ambiguousChat:
      return
        "Ambiguous chat. Delivery was skipped because the identifier does not match exactly one conversation."
    }
  }
}
