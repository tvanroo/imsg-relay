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
    #expect(prompt.contains("Connected assistants") && prompt.contains("Edit access"))
    #expect(make(fixture, -60) == nil)
    #expect(make("a\nbad-code") == nil && make("") == nil)
  }

  @Test func setupDeadlineAndDirectAccessAreDifferent() throws {
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    let codeEnd = now.addingTimeInterval(600)
    let request = CloudPairingRequest(
      requestId: "", pairCode: "test-only-demo", clientId: "", origin: "", requestedSources: [],
      requestsPhotoPreview: false, expiresAt: codeEnd)
    func prompt(endingAt end: Date?) -> String? {
      AssistantSetupPrompt.make(
        endpoint: "https://example.invalid/mcp",
        docs: "https://example.invalid/docs", request: request, trialEndsAt: end, now: now)
    }
    let paid = try #require(prompt(endingAt: nil))
    #expect(paid.contains(codeEnd.ISO8601Format()))
    #expect(paid.contains("up to 30 days"))
    #expect(paid.contains("Revoke access") && paid.contains("new code won’t disconnect"))
    #expect(!paid.contains("test drive"))
    let earlyEnd = now.addingTimeInterval(51)
    let shortTrial = try #require(prompt(endingAt: earlyEnd))
    #expect(shortTrial.contains(earlyEnd.ISO8601Format()))
    #expect(!shortTrial.contains(codeEnd.ISO8601Format()))
    #expect(shortTrial.contains("until the test drive ends") && !shortTrial.contains("30 days"))
    #expect(shortTrial.contains("enter the code from this prompt in the browser"))
    let longTrial = try #require(prompt(endingAt: codeEnd.addingTimeInterval(300)))
    #expect(longTrial.contains(codeEnd.ISO8601Format()))
    #expect(!longTrial.contains("30 days"))
    #expect(prompt(endingAt: now) == nil)
    #expect(prompt(endingAt: now.addingTimeInterval(-1)) == nil)
  }

  @MainActor @Test func expiredTrialLeavesClipboardUntouched() {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.setString("previous", forType: .string)
    let request = CloudPairingRequest(
      requestId: "", pairCode: "test-only-demo", clientId: "", origin: "", requestedSources: [],
      requestsPhotoPreview: false, expiresAt: Date().addingTimeInterval(600))
    let deadline = AssistantSetupPrompt.setupDeadline(
      request, trialEndsAt: Date().addingTimeInterval(-1))
    let copied = PairingClipboard.copy(
      "fixture", into: board, expected: board.changeCount, expires: deadline)
    #expect(!copied)
    #expect(board.string(forType: .string) == "previous")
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
