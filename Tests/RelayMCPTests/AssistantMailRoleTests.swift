import Foundation
import RelayReadModel
import Testing

@testable import RelayMCP

@Suite("Assistant role reminders")
struct AssistantMailRoleTests {
  private let a = MCPAssistantIdentity.local(token: "test-a")
  private let b = MCPAssistantIdentity.remote(deviceID: "device", grantID: "test-b")

  @Test func normalizationLimitsBytesAndRejectsControls() {
    #expect(AssistantMailRole.normalized("\n  Check the figures. \t") == "Check the figures.")
    let limit = String(repeating: "é", count: 80)
    #expect(AssistantMailRole.normalized(" " + limit) == limit)
    for invalid in [
      "", " \n", limit + "x", "A\nB", "A\rB", "A\tB", "A\0B", "A\u{2028}B",
      "A\u{2029}B", "A\u{202e}B", "A\u{2066}B", "A\u{200b}B", "A\u{ad}B", "A\u{feff}B",
    ] {
      #expect(AssistantMailRole.normalized(invalid) == nil)
    }
  }

  @Test func legacyAndMalformedRolesAreOmitted() throws {
    let legacy = AssistantMailRoute(sender: a, senderName: "A", recipient: b, recipientName: "B")
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    let data = try encoder.encode(legacy)
    var fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(Set(fields.keys) == ["id", "sender", "senderName", "recipient", "recipientName"])
    #expect(try decoder.decode(AssistantMailRoute.self, from: data) == legacy)
    fields["senderRole"] = "A\u{202E}B"
    fields["recipientRole"] = "A\nB"
    let changed = try JSONSerialization.data(withJSONObject: fields)
    #expect(try decoder.decode(AssistantMailRoute.self, from: changed) == legacy)
    let draft = AssistantMailRoute(
      sender: a, senderName: "A", recipient: .draftInbox, recipientName: "Drafts",
      senderRole: "Writer", recipientRole: "Assistant")
    #expect(draft.senderRole == "Writer")
    #expect(draft.recipientRole == nil)
  }

  @Test func roleEditsPreserveQueuedNotesAndRetryIDsAcrossRestart() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try AssistantMailStore(directory: directory)
    let original = try await store.enable(
      sender: a, senderName: "A", recipient: b, recipientName: "B")
    let requestID = UUID()
    let messageID = try await store.send(
      from: a, routeID: original.id, requestID: requestID, text: "Synthetic")
    let old = try await store.inbox(for: b)
    let edit = AssistantMailRoute(
      sender: a, senderName: "A", recipient: b, recipientName: "B",
      senderRole: " Research ", recipientRole: "Review")
    let changed = try await store.reconcile([edit])
    #expect(changed.map(\.id) == [original.id])
    let after = try AssistantMailStore(directory: directory)
    #expect(try await after.routes() == changed)
    let pending = try await after.inbox(for: b)
    #expect(pending.map(\.id) == [messageID])
    #expect(pending.first?.senderRole == "Research")
    #expect(pending.first?.expiresAt == old.first?.expiresAt)
    await #expect(throws: AssistantMailError.denied) {
      try await after.verifyInbox(for: b, messages: old)
    }
    let retry = try await after.send(
      from: a, routeID: original.id, requestID: requestID, text: "Synthetic")
    #expect(retry == messageID)
    try await after.reconcile([original])
    #expect(try await after.inbox(for: b) == old)
  }

  @Test func remindersAreOptionalOutputOnly() throws {
    for tool in MCPAssistantMailTool.allCases {
      let descriptor = tool.descriptor
      let output = try #require(descriptor["outputSchema"])
      for key in ["myRole", "senderRole", "recipientRole"] {
        #expect(descriptor["inputSchema"]?["properties"]?[key] == nil)
        #expect(throws: MCPToolValidationError.self) {
          try tool.validate(.object([key: .string("Unexpected")]))
        }
      }
      if tool == .send || tool == .ack {
        #expect(output["properties"]?["myRole"] == nil)
        continue
      }
      let list = tool == .routes ? "routes" : "messages"
      let peer = tool == .routes ? "recipientRole" : "senderRole"
      #expect(output["properties"]?["myRole"]?["maxLength"] == .int(160))
      #expect(output["required"] == .array([.string(list)]))
      let item = try #require(output["properties"]?[list]?["items"])
      #expect(item["properties"]?[peer]?["maxLength"] == .int(160))
      #expect(item["required"]?.arrayValue?.contains(.string(peer)) == false)
    }
  }
}
