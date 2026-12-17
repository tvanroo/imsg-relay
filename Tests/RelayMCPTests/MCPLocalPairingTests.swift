import Foundation
import RelayReadModel
import Testing

@testable import RelayMCP

@MainActor
struct MCPLocalPairingTests {
  @Test("Only an active local pairing advertises the temporary tool, and the code is consumed once")
  func pairingScope() async throws {
    let env = try MCPTestFixtures.makeFixtureEnvironment(sources: [], previewAllowed: false)
    defer { try? FileManager.default.removeItem(at: env.dir) }
    let token = UUID().uuidString.lowercased()
    let identity = MCPAssistantIdentity.local(token: token)
    let assistant = MCPCallerKind.localAssistant(id: token, catalogRevision: .expanded)
    var now = Date()
    let pairing = MCPLocalPairing(clock: { now })
    let server = MCPServer(
      service: env.service, policyStore: env.policyStore, caller: assistant, localPairing: pairing)
    func issue() -> MCPLocalPairing.Ticket? {
      pairing.issue(for: .claudeCode, identity: identity, confirm: { true })
    }
    func listed() async throws -> Bool {
      let reply = try await MCPTestFixtures.callServer(
        server,
        request: [
          "jsonrpc": .string("2.0"), "id": .int(1), "method": .string("tools/list"),
        ])
      let tools = try #require(reply["result"]?["tools"]?.arrayValue)
      return tools.contains { $0["name"] == .string("local_pair") }
    }
    #expect(try await !listed())
    let first = try #require(issue())
    #expect(try await listed())
    #expect(!pairing.available(for: .local))
    #expect(!pairing.available(for: .localAssistant(id: token, catalogRevision: .legacy)))
    #expect(
      !pairing.available(
        for: .remote(
          grantID: token, approvedSources: [], previewAllowed: false, deviceID: UUID().uuidString,
          catalogRevision: .expanded, grantRevision: 1)))
    let replacement = try #require(
      issue())
    let replay = pairing.redeem(first.code, caller: assistant)
    #expect(!replay)
    let accepted = pairing.redeem(replacement.code, caller: assistant)
    #expect(accepted)
    #expect(try await !listed())
    let expired = try #require(
      issue())
    now = expired.expires
    let late = pairing.redeem(expired.code, caller: assistant)
    #expect(!late)
    #expect(try await !listed())
  }
}
