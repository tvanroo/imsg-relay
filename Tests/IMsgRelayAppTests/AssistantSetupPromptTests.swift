import AppKit
import RelayMCP
import Testing

@testable import IMsgRelayApp

struct AssistantSetupPromptTests {
  private func make(_ code: String, _ lifetime: TimeInterval = 60) -> String? {
    let request = CloudPairingRequest(
      requestId: "", pairCode: code, clientId: "", origin: "", requestedSources: [],
      requestsPhotoPreview: false, expiresAt: Date().addingTimeInterval(lifetime))
    return AssistantSetupPrompt.make(
      endpoint: "https://example.invalid/mcp",
      docs: "https://example.invalid/docs", request: request)
  }

  @Test func freshCodeOnceAndNoStaleCode() throws {
    let fixture = "test-only-demo"
    let prompt = try #require(make(fixture))
    #expect(prompt.components(separatedBy: fixture).count == 2)
    #expect(prompt.contains("sources_list") && prompt.contains("Don’t repeat"))
    #expect(!prompt.contains("Never ask") && !prompt.contains("Live Mac Relay Status"))
    #expect(!prompt.localizedCaseInsensitiveContains("one-time"))
    #expect(prompt.contains("OAuth with PKCE") && prompt.contains("secure bearer-token"))
    #expect(prompt.contains("choose Confirm Mac and return to the browser to select sources"))
    #expect(make(fixture, -60) == nil)
    #expect(make("a\nbad-code") == nil && make("") == nil)
  }

  @MainActor @Test func expiryOnlyClearsTheOwnedGeneration() async throws {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let original = board.changeCount
    #expect(
      PairingClipboard.copy(
        "fixture", into: board, expected: original,
        expires: Date().addingTimeInterval(0.1)))
    #expect(board.string(forType: .string) == "fixture")
    #expect(
      !PairingClipboard.copy(
        "other", into: board, expected: original,
        expires: Date().addingTimeInterval(0.1)))
    try await Task.sleep(for: .milliseconds(300))
    #expect(board.string(forType: .string) == nil)
    #expect(
      PairingClipboard.copy(
        "fixture", into: board, expected: board.changeCount,
        expires: Date().addingTimeInterval(0.1)))
    board.clearContents()
    board.setString("later", forType: .string)
    try await Task.sleep(for: .milliseconds(300))
    #expect(board.string(forType: .string) == "later")
  }
}
