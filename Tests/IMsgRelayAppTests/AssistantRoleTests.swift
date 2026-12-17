import Foundation
import RelayMCP
import RelayReadModel
import Testing

@testable import IMsgRelayApp

struct AssistantRoleTests {
  private let local = MessageConnection(
    id: .local(token: UUID().uuidString), hubID: "local/test", name: "Helper",
    supportsSend: true, supportsReceive: true)
  private let cloud = MessageConnection(
    id: .remote(deviceID: "example", grantID: "test"), hubID: "cloud/test", name: "Helper",
    supportsSend: true, supportsReceive: true)

  @Test func upgradeAndEditPreserveDirectionsAndPermissions() throws {
    struct Legacy: Encodable {
      let send: Set<MCPAssistantIdentity>
      let receive: Set<MCPAssistantIdentity>
      let flows: [MessageDirection]
    }
    let saved = Legacy(
      send: [local.id], receive: [cloud.id],
      flows: [
        MessageDirection(sender: local.id, recipient: cloud.id, enabled: true),
        MessageDirection(sender: cloud.id, recipient: local.id, enabled: false),
      ])
    var settings = try JSONDecoder().decode(
      AssistantMailSettings.self, from: JSONEncoder().encode(saved))
    #expect(settings.roles.isEmpty)
    let setLocal = settings.setRole("  Researcher ", for: local.id)
    #expect(setLocal)
    let setCloud = settings.setRole("Travel planner", for: cloud.id)
    #expect(setCloud)
    let restored = try JSONDecoder().decode(
      AssistantMailSettings.self, from: JSONEncoder().encode(settings))
    #expect(restored == settings)
    #expect(restored.send == saved.send && restored.receive == saved.receive)
    #expect(restored.flows == saved.flows)
    let routes = restored.activeRoutes(in: [local, cloud])
    #expect(routes.count == 1)
    #expect(routes.first?.senderRole == "Researcher")
    #expect(routes.first?.recipientRole == "Travel planner")
    let cleared = settings.setRole("  ", for: local.id)
    #expect(cleared)
    #expect(settings.roles == [cloud.id: "Travel planner"])
    #expect(settings.activeRoutes(in: [local, cloud]).first?.senderRole == nil)
    #expect(settings.flows == saved.flows)
  }

  @Test func invalidInputDoesNotReplaceOrClearTheRole() {
    var settings = AssistantMailSettings()
    let maximum = String(repeating: "é", count: 80)
    let accepted = settings.setRole(maximum, for: local.id)
    #expect(accepted)
    for invalid in [maximum + "a", "Two\nlines", "A\u{202E}B", "A\u{0000}B"] {
      let changed = settings.setRole(invalid, for: local.id)
      #expect(!changed)
      #expect(settings.roles[local.id] == maximum)
    }
    let assignedDrafts = settings.setRole("Drafts", for: .draftInbox)
    #expect(!assignedDrafts)
    #expect(settings.roles[.draftInbox] == nil)
    #expect(settings.send.isEmpty && settings.receive.isEmpty && settings.flows.isEmpty)
  }

  @Test func cloudMetadataSurvivesOfflineLaunchUntilRemovalIsConfirmed() {
    var settings = AssistantMailSettings()
    let setCloud = settings.setRole("Research", for: cloud.id)
    #expect(setCloud)
    let setLocal = settings.setRole("Planning", for: local.id)
    #expect(setLocal)
    let plan = settings.deliveryPlan(
      connections: [local], local: [local.id], awaitingCloud: true, online: false)
    #expect(plan.routes.isEmpty)
    #expect(settings.roles[cloud.id] == "Research")
    _ = settings.deliveryPlan(
      connections: [local], local: [local.id], awaitingCloud: false, online: true)
    #expect(settings.roles == [local.id: "Planning"])
    settings.prune(keeping: [])
    #expect(settings.roles.isEmpty)
  }

  @Test func staleOrAmbiguousConnectionsCannotInheritRoles() throws {
    var settings = AssistantMailSettings()
    let connections = [local, cloud, .drafts]
    let targets = AssistantRoleTarget.available(connections: connections, settings: settings)
    #expect(targets.count == 2)
    let chosen = try #require(targets[local.hubID])
    let replacement = MessageConnection(
      id: .local(token: UUID().uuidString), hubID: local.hubID, name: local.name,
      supportsSend: true, supportsReceive: true)
    #expect(chosen.updated("Wrong", settings: settings, connections: [replacement]) == nil)
    #expect(
      AssistantRoleTarget.available(
        connections: [local, replacement], settings: settings
      ).isEmpty)
    let alias = MessageConnection(
      id: local.id, hubID: "local/alias", name: "Other", supportsSend: true, supportsReceive: true)
    #expect(AssistantRoleTarget.available(connections: [local, alias], settings: settings).isEmpty)
    settings = try #require(chosen.updated("Travel", settings: settings, connections: connections))
    #expect(settings.roles == [local.id: "Travel"])
    #expect(chosen.updated("Stale", settings: settings, connections: connections) == nil)
    #expect(settings.activeRoutes(in: connections).isEmpty)
  }
}
