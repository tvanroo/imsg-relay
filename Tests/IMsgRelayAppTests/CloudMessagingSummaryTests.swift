import Foundation
import RelayMCP
import RelayReadModel
import Testing

@testable import IMsgRelayApp

@MainActor
struct CloudMessagingSummaryTests {
  @Test func messagingWithoutAnySharedSources() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    for (send, receive, direction) in [
      (true, false, "Send only"), (false, true, "Receive only"), (true, true, "Send and receive"),
    ] {
      let grant = CloudAuthorizedGrant(
        grantId: "fixture", clientId: "client", clientName: "Assistant", deviceId: "mac",
        sources: [], allowsPhotoPreview: false, expiresAt: now.addingTimeInterval(600),
        catalogRevision: 2, allowsAssistantSend: send, allowsAssistantReceive: receive)
      let row = CloudAssistantAccess(grant: grant, policy: .empty, deviceID: "mac", now: now)
      #expect(row.allowed.isEmpty)
      #expect(row.state == .ready)
      #expect(row.badge(bridge: "Connected") == "Connected")
      #expect(row.badge(bridge: "Offline") == "Offline")
      #expect(row.summary.contains(direction))
      #expect(row.matches("Assistant messaging"))
      #expect(!row.matches("Read only"))
      #expect(!row.matches("No access"))
      #expect(row.guidance == nil)
      let expired = CloudAssistantAccess(
        grant: grant, policy: .empty, deviceID: "mac", now: grant.expiresAt)
      #expect(expired.state == .expired)
      #expect(expired.messagingLabel == nil)
    }
  }
}
