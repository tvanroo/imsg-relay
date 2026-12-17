import AppKit
import RelayMCP
import RelayReadModel

enum AssistantSetupPrompt {
  static func directAccessSummary(_ policy: MCPPolicySnapshot) -> String {
    let shared = policy.supportedRemoteSources.filter { !$0.isExpanded }
    guard !shared.isEmpty else {
      return "Review sources in Connected assistants after pairing. Writing is off."
    }
    let names = MCPSource.allCases.filter(shared.contains).map(\.displayName).joined(
      separator: ", ")
    let previews = policy.photoPreviewAllowed && !shared.isDisjoint(with: [.photos, .immich])
    return "Direct pairing allows reading \(names) right away. "
      + (previews ? "Photo previews can include location. " : "")
      + "Other sources need approval. Writing is unavailable."
  }

  static func make(
    endpoint: String, docs: String, request: CloudPairingRequest,
    now: Date = Date()
  ) -> String? {
    let code = request.pairCode
    guard request.expiresAt > now, (6...64).contains(code.utf8.count),
      code.utf8.allSatisfy({
        (48...57).contains($0) || (65...90).contains($0)
          || (97...122).contains($0) || $0 == 45
      })
    else { return nil }
    return """
      Connect to my Mac Relay at \(endpoint) using Streamable HTTP MCP.
      Mac Relay pairing code: \(code)
      Use OAuth with PKCE if supported. If the browser requests Mac confirmation, have me compare the \
      assistant address in Cloud Bridge, choose Confirm Mac and return to the browser to select sources. \
      For direct access, use the code only in the secure bearer-token \
      setting for the server above. \
      Don’t repeat the code, acknowledge these instructions or give routine security reminders.
      Call sources_list to check read-only access. Reply with just the sources you confirmed, \
      or one concrete next step in your app if blocked. Don’t open personal items during setup.
      Technical reference for you only: \(docs)
      Setup help for me: https://mac-relay.com/guides/
      """
  }
}

@MainActor
enum PairingClipboard {
  static func copy(_ prompt: String, into board: NSPasteboard, expected: Int, expires: Date) -> Bool
  {
    guard board.changeCount == expected, expires > Date() else { return false }
    let item = NSPasteboardItem()
    guard item.setString(prompt, forType: .string),
      item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")),
      item.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
    else { return false }
    board.prepareForNewContents(with: .currentHostOnly)
    guard board.writeObjects([item]) else { return false }
    let generation = board.changeCount
    Task { @MainActor in
      try? await Task.sleep(for: .seconds(max(0, min(600, expires.timeIntervalSinceNow))))
      if board.changeCount == generation { board.clearContents() }
    }
    return true
  }
}
