import Foundation
import RelayReadModel

public enum JSONHarnessLayout: Sendable {
  case mcpServers
  case openClaw
  case vsCodeUser

  public init(harness: HarnessID) {
    switch harness {
    case .openClaw:
      self = .openClaw
    case .vsCodeCopilot:
      self = .vsCodeUser
    case .claudeDesktop, .claudeCode, .cursor, .codexCLI, .antigravity, .geminiCLI, .windsurf:
      self = .mcpServers
    }
  }
}

public struct JSONInspectResult: Equatable, Sendable {
  public let isConfigured: Bool
  public let hasConflict: Bool
  public let conflictReason: String?
  public let remoteGatewayReason: String?
  public let existingEntryJSON: String?
  public let assistantIdentity: MCPAssistantIdentity?

  public init(
    isConfigured: Bool,
    hasConflict: Bool,
    conflictReason: String?,
    remoteGatewayReason: String?,
    existingEntryJSON: String?,
    assistantIdentity: MCPAssistantIdentity? = nil
  ) {
    self.isConfigured = isConfigured
    self.hasConflict = hasConflict
    self.conflictReason = conflictReason
    self.remoteGatewayReason = remoteGatewayReason
    self.existingEntryJSON = existingEntryJSON
    self.assistantIdentity = assistantIdentity
  }
}

public struct JSONInstallEditResult: Equatable, Sendable {
  public let updatedData: Data
  public let previousEntryJSON: String?
  public let changed: Bool
  public let redactedDiff: String

  public init(
    updatedData: Data,
    previousEntryJSON: String?,
    changed: Bool,
    redactedDiff: String
  ) {
    self.updatedData = updatedData
    self.previousEntryJSON = previousEntryJSON
    self.changed = changed
    self.redactedDiff = redactedDiff
  }
}

public struct JSONUndoEditResult: Equatable, Sendable {
  public let updatedData: Data
  public let changed: Bool
  public let restoredPreviousEntry: Bool

  public init(updatedData: Data, changed: Bool, restoredPreviousEntry: Bool) {
    self.updatedData = updatedData
    self.changed = changed
    self.restoredPreviousEntry = restoredPreviousEntry
  }
}
