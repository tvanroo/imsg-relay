import CryptoKit
import Foundation
import RelayMCP
import Testing

@testable import IMsgRelayApp

struct BrowserSetupTests {
  let server = "https://mcp.mac-relay.com/mcp"
  let now = Date(timeIntervalSince1970: 2_000_000_000)

  @Test func waitingLinkDoesNotExposeReceipt() throws {
    let secret = String(repeating: "b", count: 64)
    let reference = SHA256.hash(data: Data(secret.utf8)).map { String(format: "%02x", $0) }.joined()
    let response = BrowserSetup.Response(
      reference: reference, receipt: secret,
      expires: now.timeIntervalSince1970 + 600, requested: nil)
    let setup = try BrowserSetup(endpoint: server, response: response, pending: true, now: now)
    let prompt = AssistantSetupPrompt.waiting(
      for: setup, availability: .inactive, needsPermission: false)
    #expect(prompt.contains("90-minute") && prompt.contains("$10 USD/year"))
    #expect(prompt.contains("Reuse a working Mac Relay connection first"))
    #expect(prompt.contains("this app’s custom MCP settings"))
    #expect(!prompt.contains("Gemini") && !prompt.contains("ChatGPT"))
    #expect(prompt.components(separatedBy: setup.address).count == 2)
    #expect(prompt.components(separatedBy: "\n").contains(server + "/" + reference))
    #expect(!prompt.contains(secret) && !prompt.contains("mrx1-"))
    #expect(throws: URLError.self) {
      try BrowserSetup(endpoint: server, response: response, pending: false, now: now)
    }
    #expect(throws: URLError.self) {
      try BrowserSetup(endpoint: server, response: response, pending: true, now: setup.expires)
    }
    #expect(throws: URLError.self) {
      try BrowserSetup(endpoint: server + ".invalid", response: response, pending: true, now: now)
    }
    let forged = BrowserSetup.Response(
      reference: secret, receipt: secret, expires: response.expires, requested: nil)
    #expect(throws: URLError.self) {
      try BrowserSetup(endpoint: server, response: forged, pending: true, now: now)
    }
    let offline = AssistantSetupPrompt.waiting(
      for: setup, availability: .disconnected(trialEndsAt: nil), needsPermission: false)
    #expect(offline.contains("Reconnect") && !offline.contains("$10"))
  }

  @Test func activeLinkUsesOneLineAndKeepsExchangeSeparate() throws {
    let response = BrowserSetup.Response(
      reference: String(repeating: "a", count: 64), receipt: nil,
      expires: now.timeIntervalSince1970 + 599, requested: nil)
    let setup = try BrowserSetup(endpoint: server, response: response, pending: false, now: now)
    let request = CloudPairingRequest(
      requestId: "", pairCode: "mrx1-test-only-link", clientId: "",
      origin: "", requestedSources: [], requestsPhotoPreview: false, expiresAt: setup.expires,
      oneTime: true)
    let prompt = try #require(
      AssistantSetupPrompt.make(endpoint: server, docs: "", request: request, now: now, link: setup)
    )
    #expect(prompt.components(separatedBy: "\n").filter { $0 == setup.address }.count == 1)
    #expect(prompt.contains("Keep the full Server URL for OAuth"))
    #expect(prompt.contains("/docs → setupInfo.connection"))
    #expect(prompt.contains("this app’s custom MCP settings"))
    #expect(prompt.contains("Don’t switch apps or guess menus"))
    #expect(prompt.utf8.count < 1100)
    #expect(prompt.contains("After private exchange, use only \(server) for MCP"))
    #expect(!setup.address.contains(request.pairCode))
    #expect(prompt.components(separatedBy: request.pairCode).count == 2)
    #expect(prompt.contains("No manual code entry") && prompt.contains("Confirm Mac"))
    #expect(
      AssistantSetupPrompt.make(
        endpoint: "https://staging-mcp.mac-relay.com/mcp", docs: "",
        request: request, now: now, link: setup) == nil)
  }
}
