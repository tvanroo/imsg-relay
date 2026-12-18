import Foundation
import RelayCore
import RelayMCP
import RelayReadModel
import Testing

@testable import IMsgRelayApp

@MainActor
struct CloudAssistantStatusTests {
  private let now = Date()
  private func fixture(
    sources: Set<MCPSource> = [.messages], pending: Bool = false, expired: Bool = false,
    revoked: Bool = false, device: String = "mac", revision: Int = 1, expiry: Date? = nil
  ) -> CloudAuthorizedGrant {
    CloudAuthorizedGrant(
      grantId: "grant", clientId: "assistant", clientName: "Assistant", deviceId: device,
      sources: sources, allowsPhotoPreview: false,
      expiresAt: expiry ?? now.addingTimeInterval(expired ? -30 : 300),
      isRevoked: revoked, grantRevision: revision, catalogRevision: 2,
      requestedSources: pending ? sources.union([.mail]) : sources,
      pendingApproval: pending)
  }

  private func withModel(
    defaults: UserDefaults = .standard, _ run: (RelayMCPViewModel) async throws -> Void
  ) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = MCPPolicyStore(fileURL: root.appendingPathComponent("policy.json"))
    let model = RelayMCPViewModel(
      policyStore: store,
      receiptStore: HarnessReceiptStore(fileURL: root.appendingPathComponent("receipts.json")),
      identityStore: DeviceIdentityStore(
        stateFileURL: root.appendingPathComponent("identity.json")),
      cloudClient: MockCloudBridgeClient(), tccChecker: StaticTCCAuthorizationChecker(),
      userDefaults: defaults)
    model.cloudState.deviceId = "mac"
    model.cloudState.selectedSlot = 1
    try await run(model)
  }

  @Test func separateNamesForConnectionsWithTheSameClientDoNotChangeAccess() async throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let first = fixture(pending: true)
    let second = CloudAuthorizedGrant(
      grantId: "second", clientId: first.clientId, clientName: first.clientName, deviceId: "mac",
      sources: [], allowsPhotoPreview: false, expiresAt: now.addingTimeInterval(300))
    try await withModel(defaults: defaults) { model in
      model.grants = [first, second]
      let before = model.grantGeneration
      let policy = model.policy
      model.renameConnection(first, to: "  Dot  ")
      let rows = model.assistantRows(immich: nil)
      #expect(rows.map(\.title) == ["Dot · Assistant · grant", "Assistant · second"])
      #expect(model.assistantAccess(for: first).matches("Dot"))
      #expect(model.assistantAccess(for: second).state == .noSources)
      #expect(model.environmentStore.nickname(for: first, in: .production).isEmpty)
      #expect(model.nickname(for: fixture(device: "other")).isEmpty)
      #expect(model.grantGeneration == before)
      #expect(model.policy == policy)
      #expect(model.grants == [first, second])
    }
    try await withModel(defaults: defaults) { model in
      model.grants = [second, first]
      #expect(model.nickname(for: first) == "Dot")
      #expect(model.nickname(for: second).isEmpty)
      model.renameConnection(first, to: "")
      #expect(model.assistantAccess(for: first).displayLabel == first.connectionLabel)
    }
  }

  @Test func inactiveRequestsNeverAskForReview() async throws {
    try await withModel { model in
      for grant in [
        fixture(pending: true, expired: true), fixture(pending: true, revoked: true),
        fixture(pending: true, device: "another"),
      ] {
        model.grants = [grant]
        #expect(!model.assistantAccess(for: grant).canEdit)
        let recovery = model.recoveryForMissingGrant(grant)
        #expect(recovery != nil)
        #expect(model.effectiveCloudSources(for: grant).isEmpty)
      }
    }
  }

  private func access(_ grant: CloudAuthorizedGrant, policy: MCPPolicySnapshot)
    -> CloudAssistantAccess
  {
    CloudAssistantAccess(grant: grant, policy: policy, deviceID: "mac", now: now)
  }

  @Test func durableGrantLabelRequiresActiveConnectionAndExactTimestamp() {
    let durable = Date(timeIntervalSince1970: 253_402_300_799)
    let policy = MCPPolicySnapshot(local: [.messages], remote: [.messages])
    let active = access(fixture(expiry: durable), policy: policy)
    #expect(active.dateLabel == "Until revoked")
    #expect(active.summary.hasSuffix("Until revoked"))
    #expect(
      access(fixture(revoked: true, expiry: durable), policy: policy).dateLabel == "Unavailable")
    #expect(
      access(fixture(device: "other", expiry: durable), policy: policy).dateLabel == "Unavailable")
    for date in [now.addingTimeInterval(5400), durable.addingTimeInterval(-1)] {
      let timed = access(fixture(expiry: date), policy: policy)
      #expect(timed.dateLabel == "Expires " + date.formatted(date: .abbreviated, time: .shortened))
    }
    #expect(access(fixture(expired: true), policy: policy).dateLabel.hasPrefix("Expired "))
  }

  @Test func legacyRequestsNeverRequireAnotherReviewOrActivateUnapprovedSources() {
    let policy = MCPPolicySnapshot(local: [.messages, .mail], remote: [.messages, .mail])
    let mixed = access(fixture(pending: true), policy: policy)
    let pending = access(fixture(sources: [], pending: true), policy: policy)
    for row in [mixed, pending] {
      #expect(row.status(for: .mail) == "Off")
      #expect(!row.matches("review"))
      #expect(row.canEdit)
    }
    #expect(mixed.allowed == [.messages])
    #expect(mixed.state == .ready)
    #expect(mixed.badge(bridge: "Connected") == "Connected")
    #expect(mixed.badge(bridge: "Offline") == "Offline")
    #expect(mixed.guidance == nil)
    #expect(mixed.status(for: .messages) == "Read only")
    #expect(mixed.summary.hasPrefix("Can read 1 source · "))
    #expect(mixed.matches("can read"))
    #expect(pending.allowed.isEmpty)
    #expect(pending.state == .noSources)
    #expect(pending.badge(bridge: "Connected") == "No access")
    #expect(pending.summary.hasPrefix("No sources shared · "))
    #expect(!pending.matches("read only"))
    #expect(!mixed.matches("new permission"))
  }

  @Test(arguments: [true, false])
  func hubShowsOnlyApprovedReadsInBothViews(flows: Bool) {
    let policy = MCPPolicySnapshot(local: [.messages], remote: [.messages])
    for grant in [
      fixture(expired: true), fixture(sources: [], pending: true), fixture(sources: [.mail]),
    ] {
      let connection = access(grant, policy: policy)
      let row = HubRow.cloudAssistant(
        connection, sources: "No sources", bridge: "Connected", flows: flows)
      #expect(row.title == grant.connectionLabel)
      #expect(row.destination == nil)
      #expect(row.detail == "Cloud Bridge · " + connection.summary)
      #expect(row.guidance == connection.guidance)
      #expect(!row.matches("Read only"))
      #expect(!row.matches("Connected"))
    }
    let partial = HubRow.cloudAssistant(
      access(fixture(pending: true), policy: policy),
      sources: "Messages", bridge: "Connected", flows: flows)
    #expect(partial.matches("Messages"))
    #expect(partial.matches(flows ? "Source access" : "Can read"))
    #expect(!partial.matches("Read only"))
    #expect(partial.matches("Connected"))
    #expect(!partial.matches("Needs review"))
    #expect((partial.destination != nil) == flows)
    let blocked = HubRow.localAssistant(
      id: "local", name: "Assistant", installed: true, sources: nil, flows: flows)
    #expect(blocked.title == "Assistant")
    #expect(blocked.destination == nil)
    #expect(blocked.matches("No read access"))
    #expect(!blocked.matches("Read only"))
    let local = HubRow.localAssistant(
      id: "local", name: "Assistant", installed: true, sources: "Notes", flows: flows)
    #expect(local.matches("Notes"))
    #expect(local.matches(flows ? "Source access" : "Can read"))
    #expect(!local.matches("Read only"))
    #expect((local.destination != nil) == flows)
  }

  @Test func readSummaryCountsOnlyCurrentlyAllowedSources() {
    let grant = fixture(sources: [.messages, .contacts])
    let both = MCPPolicySnapshot(local: grant.sources, remote: grant.sources)
    let one = MCPPolicySnapshot(local: grant.sources, remote: [.contacts])
    #expect(access(grant, policy: both).summary.hasPrefix("Can read 2 sources · "))
    #expect(access(grant, policy: one).summary.hasPrefix("Can read 1 source · "))
  }

  @Test func loweringACeilingDoesNotBlockReviewOfAnotherSource() {
    let grant = fixture(pending: true)
    for policy in [MCPPolicySnapshot.empty, MCPPolicySnapshot(local: [.messages])] {
      let row = access(grant, policy: policy)
      #expect(row.allowed.isEmpty)
      #expect(
        row.status(for: .messages)
          == (policy.local.isEmpty ? "Off on this Mac" : "Off in Cloud Bridge"))
      #expect(row.status(for: .mail) == "Off on this Mac")
      let draft = AssistantDraft(grant: grant, policy: policy)
      #expect(draft.enabled.isEmpty)
      #expect(draft.permitted(for: grant, policy: policy))
    }
  }

  @Test func expirationOverridesPendingAndTransportAtTheDeadline() {
    let grant = fixture(pending: true)
    let policy = MCPPolicySnapshot(local: [.messages], remote: [.messages])
    let row = CloudAssistantAccess(
      grant: grant, policy: policy, deviceID: "mac", now: grant.expiresAt)
    #expect(row.state == .expired)
    #expect(!row.canEdit)
    #expect(row.state != .missingSelection)
    #expect(row.allowed.isEmpty)
    #expect(row.status(for: .mail) == "Expired")
    #expect(row.summary.hasPrefix("Expired"))
    #expect(row.badge(bridge: "Connected") == "Expired")
    #expect(!row.matches("review"))
  }

  @Test func missingSelectionAndIntentionalOffAreDifferent() {
    let policy = MCPPolicySnapshot(local: [.messages, .mail], remote: [.messages, .mail])
    let missing = access(fixture(sources: [.messages, .mail]), policy: policy)
    #expect(missing.state == .missingSelection)
    #expect(missing.allowed == [.messages])
    #expect(missing.status(for: .mail) == "Missing selection")
    let off = access(fixture(sources: []), policy: policy)
    #expect(off.badge(bridge: "Connected") == "No access")
    #expect(off.canEdit)
    #expect(off.state == .noSources)
    let ready = access(fixture(), policy: policy)
    #expect(ready.badge(bridge: "Offline") == "Offline")
    #expect(ready.guidance == nil)
  }

  @Test func oldStatusCannotResurrectRemovedGrantsOrClearNewerChoices() async throws {
    try await withModel { model in
      let first = fixture(pending: true)
      let next = fixture(revision: 2)
      let client = try #require(model.cloudClient as? MockCloudBridgeClient)
      try await client.seedOccupiedSlot(slot: 1, deviceId: "mac", publicKey: client.issuerPublicKey)
      let seed = try await client.fetchStatus(deviceId: "mac")
      let old = CloudRemoteStatus(
        licenseId: seed.licenseId, plan: seed.plan, state: seed.state,
        periodEnd: seed.periodEnd, graceEnd: seed.graceEnd, serverEpoch: seed.serverEpoch,
        entitlementJWT: nil, devices: seed.devices, grants: [first])
      model.remoteStatus = old
      model.grants = [first]
      // Grant changes and the late status reply share the same license epoch.
      let applied = await model.refreshCloudStatus { _ in
        model.grants = []
        return old
      }
      #expect(!applied)
      #expect(model.grants.isEmpty)
      #expect(model.recoveryForMissingGrant(first) != nil)
      #expect(model.effectiveCloudSources(for: first).isEmpty)
      let overwritten = await model.refreshCloudStatus { _ in
        model.grants = [next]
        return old
      }
      #expect(!overwritten)
      #expect(model.grants == [next])
      #expect(model.recoveryForMissingGrant(first) == nil)
      #expect(model.effectiveCloudSources(for: first).isEmpty)
      let staleError = await model.refreshCloudStatus { _ in
        model.grants = [first]
        throw CloudBridgeError.deviceNotBound
      }
      #expect(!staleError)
      #expect(model.grants == [first])
      #expect(model.remoteStatus != nil)
      #expect(model.cloudErrorMessage == nil)
    }
  }
}
