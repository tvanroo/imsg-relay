import Foundation
import RelayReadModel

/// An expanded launcher is recognized only as an exact, managed stdio entry. The capability
/// belongs in that user's client configuration, never in a plan, receipt or subprocess argument.
struct HarnessLauncher: Sendable, CustomStringConvertible {
  static let environmentKey = "MAC_RELAY_MCP_ASSISTANT_TOKEN"
  static let expandedArguments = ["mcp", "--catalog-revision", "2"]
  static let legacyArguments = ["mcp"]

  let token: String?
  var description: String { token == nil ? "Legacy launcher" : "Expanded launcher (redacted)" }
  var identity: MCPAssistantIdentity? { token.map { .local(token: $0) } }
  var args: [String] { token == nil ? Self.legacyArguments : Self.expandedArguments }

  init(token: String?) throws {
    if let token, MCPLocalAssistantCredential(token: token) == nil {
      throw HarnessInstallerError.malformedConfiguration(
        "Invalid assistant credential. Create a new local connection.")
    }
    self.token = token
  }

  static func checkRestorable(_ previous: String) throws {
    guard !previous.contains(environmentKey) else {
      throw HarnessInstallerError.conflictingEntry(
        "An existing assistant credential is in a modified entry. Remove it in the client before repairing."
      )
    }
  }
}
