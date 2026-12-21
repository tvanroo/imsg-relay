import AppKit
import RelayMCP
import RelayReadModel
import Testing

@testable import IMsgRelayApp

struct AssistantSetupPromptTests {
  @Test func guidedSetupUsesOneTemporaryAddress() throws {
    let now = Date()
    let link = try BrowserSetup(
      endpoint: "https://staging-mcp.mac-relay.com/mcp",
      response: .init(
        reference: String(repeating: "a", count: 64), receipt: nil,
        expires: now.timeIntervalSince1970 + 60, requested: nil), pending: false, now: now)
    for target in [SetupDestination.gemini, .grok] {
      #expect(target.payload(for: link) == link.address)
      #expect(target.settings?.scheme == "https")
      #expect(target.settings?.absoluteString.contains(link.reference) == false)
    }
    let message = try #require(SetupDestination.muse.payload(for: link))
    #expect(message.components(separatedBy: link.address).count == 2)
    #expect(message.contains("Custom Connector") && message.contains("OAuth"))
    #expect(message.contains(SetupDestination.check))
    #expect(SetupDestination.general.payload(for: link) == nil)
    for target in SetupDestination.allCases {
      #expect(target.payload(for: link, now: link.expires) == nil)
    }
  }

  private func make(_ code: String, _ lifetime: TimeInterval = 60, oneTime: Bool = true) -> String?
  {
    let request = CloudPairingRequest(
      requestId: "", pairCode: code, clientId: "", origin: "", requestedSources: [],
      requestsPhotoPreview: false, expiresAt: Date().addingTimeInterval(lifetime), oneTime: oneTime)
    return AssistantSetupPrompt.make(
      endpoint: "https://example.invalid/mcp",
      docs: "https://example.invalid/docs", request: request)
  }

  @Test func freshCodeOnceAndNoStaleCode() throws {
    let fixture = "mrx1-test-only-demo"
    let prompt = try #require(make(fixture))
    #expect(prompt.components(separatedBy: fixture).count == 2)
    #expect(prompt.contains("sources_list") && prompt.contains("Don’t repeat"))
    #expect(prompt.contains("One-time setup code"))
    #expect(prompt.contains("refresh tools/list and sources_list"))
    #expect(prompt.contains("permission change or denial"))
    #expect(prompt.contains("assistant_routes if offered"))
    #expect(prompt.contains("OAuth with PKCE") && prompt.contains("secure credential store"))
    #expect(prompt.contains("https://example.invalid/pair/exchange"))
    #expect(!prompt.contains("secure bearer-token"))
    #expect(prompt.contains("approve access on my Mac and choose Connect in the browser"))
    #expect(prompt.contains("Connected assistants") && prompt.contains("Edit access"))
    #expect(prompt.contains("free Local MCP"))
    #expect(make(fixture, -60) == nil)
    #expect(make(fixture, oneTime: false) == nil)
    #expect(make("old1-demo-code") == nil)
    #expect(make("mrx1-dem0-code-test\n") == nil)
    #expect(make("mrx1-deMo-code-test") == nil)
    #expect(make("a\nbad-code") == nil && make("") == nil)
  }

  @Test func codeFreePromptExplainsOnlyTheRelevantNextStep() {
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    let end = now.addingTimeInterval(90 * 60)
    func resolve(
      bound: Bool = true, online: Bool = false, trial: Date? = nil, eligible: Bool? = true
    ) -> CloudPromptAvailability {
      .resolve(
        preview: false, bound: bound, endingTrial: false, eligible: eligible,
        online: online, trialEndsAt: trial, now: now)
    }
    #expect(resolve(online: true) == .connected(trialEndsAt: nil))
    #expect(resolve(online: true, trial: end) == .connected(trialEndsAt: end))
    #expect(resolve(online: true, trial: now) == .inactive)
    #expect(resolve(online: true, eligible: false) == .inactive)
    #expect(resolve(bound: false) == .inactive)
    #expect(resolve(eligible: nil) == .disconnected(trialEndsAt: nil))
    let inactive = AssistantSetupPrompt.instructions(for: .inactive)
    #expect(inactive.contains("$10 USD/year"))
    #expect(inactive.contains("free Local MCP"))
    #expect(inactive.contains("initiate a purchase"))
    let offline = AssistantSetupPrompt.instructions(for: resolve(trial: end))
    #expect(offline.contains("temporarily disconnected") && offline.contains("90-minute"))
    #expect(!offline.contains("$10"))
    let online = AssistantSetupPrompt.instructions(
      for: resolve(online: true), needsPermission: true)
    #expect(online.contains("Cloud permissions"))
    for prompt in [inactive, offline, online, AssistantSetupPrompt.instructions(for: .preview)] {
      #expect(!prompt.contains("mrx1-"))
      #expect(!prompt.contains("One-time setup code"))
      #expect(!prompt.contains("/pair/exchange"))
    }
  }

  @Test func singleUseSetupIsBoundedByTheTestDrive() throws {
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    let codeEnd = now.addingTimeInterval(600)
    let request = CloudPairingRequest(
      requestId: "", pairCode: "mrx1-test-only-demo", clientId: "", origin: "",
      requestedSources: [],
      requestsPhotoPreview: false, expiresAt: codeEnd, oneTime: true)
    func prompt(endingAt end: Date?) -> String? {
      AssistantSetupPrompt.make(
        endpoint: "https://example.invalid/mcp",
        docs: "https://example.invalid/docs", request: request, trialEndsAt: end, now: now)
    }
    let paid = try #require(prompt(endingAt: nil))
    #expect(paid.contains(codeEnd.ISO8601Format()))
    #expect(!paid.contains("30 days"))
    #expect(paid.contains("paid Cloud Bridge is connected"))
    #expect(!paid.contains("test drive"))
    let earlyEnd = now.addingTimeInterval(51)
    let shortTrial = try #require(prompt(endingAt: earlyEnd))
    #expect(shortTrial.contains(earlyEnd.ISO8601Format()))
    #expect(!shortTrial.contains(codeEnd.ISO8601Format()))
    #expect(
      shortTrial.contains("90-minute Cloud Bridge test drive ends")
        && !shortTrial.contains("30 days"))
    #expect(shortTrial.contains("enter the code in the browser"))
    let longTrial = try #require(prompt(endingAt: codeEnd.addingTimeInterval(300)))
    #expect(longTrial.contains(codeEnd.ISO8601Format()))
    #expect(!longTrial.contains("30 days"))
    #expect(prompt(endingAt: now) == nil)
    #expect(prompt(endingAt: now.addingTimeInterval(-1)) == nil)
  }

  @MainActor @Test func maskEndsTheCountdownAndTheNextConnectionStartsEmpty() {
    let mask = "••••-••••-demo"
    #expect(RelayMCPViewModel.pairCodeMatchesMask("mrx1-test-only-demo", mask: mask))
    #expect(RelayMCPViewModel.pairCodeMatchesMask("test-only-demo", mask: mask))
    #expect(!RelayMCPViewModel.pairCodeMatchesMask("test-test-only-demo", mask: mask))
    #expect(!RelayMCPViewModel.pairCodeMatchesMask("mrx1-test-only-none", mask: mask))
    var draft = DirectPairingDraft()
    let policy = MCPPolicySnapshot(local: [.messages], remote: [.messages])
    draft.selectAll(true, in: policy)
    draft.mail(send: true, receive: false)
    let receipt = draft.finishCopy()
    #expect(receipt.contains("Messages"))
    #expect(receipt.contains("Share assistant notes and prepare drafts"))
    #expect(draft == DirectPairingDraft())
  }

  @MainActor @Test func expiredTrialLeavesClipboardUntouched() {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.setString("previous", forType: .string)
    let request = CloudPairingRequest(
      requestId: "", pairCode: "mrx1-test-only-demo", clientId: "", origin: "",
      requestedSources: [],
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
