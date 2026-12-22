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
    #expect(prompt.contains("Check this session’s tools once"))
    #expect(prompt.contains("create a Custom Connector in this chat"))
    #expect(prompt.contains("Show the Connect button here"))
    #expect(!prompt.contains("one verified custom MCP step"))
    #expect(prompt.contains("If Dot or ChatGPT needs manual setup"))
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
    #expect(prompt.contains("full Server URL only in the MCP connector"))
    #expect(prompt.contains("https://chatgpt.com/plugins → Add → Add custom MCP server"))
    #expect(prompt.contains("create a Custom Connector in this chat"))
    #expect(prompt.contains("Show the Connect button here"))
    #expect(!prompt.contains("one verified custom MCP step"))
    #expect(prompt.contains("Never browse the Server URL"))
    #expect(prompt.utf8.count < 930)
    #expect(prompt.contains("Keep OAuth. Skip Advanced. Create as a plugin."))
    let reconnect = try #require(prompt.range(of: "Connect or Reconnect"))
    let fallback = try #require(prompt.range(of: setup.address))
    let newConnection = try #require(prompt.range(of: "create a Custom Connector"))
    #expect(reconnect.lowerBound < newConnection.lowerBound)
    #expect(newConnection.lowerBound < fallback.lowerBound)
    #expect(prompt.contains("Don’t add a duplicate"))
    #expect(prompt.contains("On failure report the error"))
    #expect(prompt.contains("Connect in the browser") && prompt.contains("Don’t activate a trial"))
    #expect(prompt.contains("prefer free Local MCP"))
    #expect(!prompt.contains("exchange") && !prompt.contains("mrx1-"))
    #expect(!setup.address.contains(request.pairCode))
    #expect(!prompt.contains(request.pairCode))
    #expect(prompt.contains("sources_list") && prompt.contains("report only the count and stop"))
    #expect(
      AssistantSetupPrompt.make(
        endpoint: "https://staging-mcp.mac-relay.com/mcp", docs: "",
        request: request, now: now, link: setup) == nil)
  }
}

extension BrowserSetupTests {
  @Test func assistantRendezvousUsesOnlyCanonicalLinks() throws {
    let code = "012345abcdef"
    let shared = "mac-relay://assistant/choose#"
    #expect(AssistantDeviceCode.link(try #require(URL(string: shared + code))) == code)
    let link = "mac-relay://claude/choose#"
    #expect(AssistantDeviceCode.normalize("0123 45AB-CDEF") == code)
    #expect(AssistantDeviceCode.link(try #require(URL(string: link + code))) == code)
    for invalid in [
      shared + code + "0", "mac-relay://assistant/choose?return=other#" + code,
      link + code + "0", link + "xyz", link + "0123-45ab-cdef",
      "mac-relay://claude/choose?next=other#" + code,
      "mac-relay://claude.example.com/choose#" + code,
      "https://claude/choose#" + code,
    ] {
      let url = try #require(URL(string: invalid))
      #expect(AssistantDeviceCode.link(url) == nil)
    }
  }
}
