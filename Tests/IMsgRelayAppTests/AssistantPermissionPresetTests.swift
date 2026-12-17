import AppKit
import RelayMCP
import RelayReadModel
import SwiftUI
import Testing

@testable import IMsgRelayApp

@MainActor
struct AssistantPermissionPresetTests {
  private let first = MCPAssistantIdentity.local(token: UUID().uuidString)
  private let second = MCPAssistantIdentity.local(token: UUID().uuidString)

  @Test func reviewNamesOnlyNewReadsAndClearsWhenRemoved() throws {
    let policy = MCPPolicySnapshot(local: [.messages, .contacts, .notes])
    var saved = AssistantDraft()
    saved.legacy = [.messages]
    for preset in AssistantPermissionPreset.allCases {
      var draft = preset.sources(saved: saved, policy: policy, grant: nil)
      let notice = try #require(draft.newReadNotice(comparedTo: saved))
      #expect(notice.contains(MCPSource.contacts.displayName))
      #expect(notice.contains(MCPSource.notes.displayName))
      #expect(!notice.contains(MCPSource.messages.displayName))
      draft.legacy = saved.legacy
      #expect(draft.newReadNotice(comparedTo: saved) == nil)
      draft.legacy = []
      #expect(draft.newReadNotice(comparedTo: saved) == nil)
    }
  }

  private func grant(send: Bool = false, receive: Bool = false) -> CloudAuthorizedGrant {
    CloudAuthorizedGrant(
      grantId: "one", clientId: "assistant", clientName: "Synthetic", deviceId: "mac",
      sources: [.messages, .photos], allowsPhotoPreview: true,
      expiresAt: Date().addingTimeInterval(600), catalogRevision: 2,
      allowsAssistantSend: send, allowsAssistantReceive: receive)
  }

  @Test func permissionsAreStagedAndNoSendingStopsOnlyOutboundFlows() {
    let inbound = MessageDirection(sender: second, recipient: first, enabled: true)
    let outbound = MessageDirection(sender: first, recipient: second, enabled: true)
    let original = AssistantMailSettings(
      send: [first, second], receive: [first, second], flows: [inbound, outbound])
    var plan = AssistantPermissionPlan(target: .local(.codexCLI, first), settings: original)
    plan.choose(.noSending, grant: nil)
    #expect(plan.original == original)
    #expect(plan.stopsFlows)
    #expect(plan.narrowed.send == [second])
    #expect(plan.narrowed.receive == [first, second])
    #expect(plan.requested.flows.map(\.enabled) == [true, false])
    plan.choose(.readOnly, grant: nil)
    #expect(plan.requested.flows.map(\.enabled) == [false, false])
    #expect(plan.requested.receive == [second])
    plan.original = plan.requested
    plan.choose(.fullAccess, grant: nil)
    #expect(plan.narrowed.send == [second])
    #expect(plan.requested.send == [first, second])
    #expect(plan.requested.flows.map(\.enabled) == [false, false])
  }

  @Test func stagedSourcesNeverAddLocationsOrRaiseLimits() throws {
    var policy = MCPPolicySnapshot(local: [.messages, .photos, .mail, .whatsapp, .folders])
    policy.localAssistants[HarnessID.codexCLI.rawValue] = first
    try policy.enableIndividualLocalAccess()
    var saved = AssistantDraft()
    saved.selections[.mail] = MCPResourceSelection(resourceIDs: ["one"])
    saved.selections[.mail]?.canReadContent = true
    saved.selections[.whatsapp] = MCPResourceSelection(resourceIDs: [])
    saved.selections[.folders] = MCPResourceSelection(resourceIDs: ["missing"])
    let full = AssistantPermissionPreset.fullAccess.sources(
      saved: saved, policy: policy, grant: nil)
    #expect(full.legacy == [.messages, .photos])
    #expect(full.localPreviews == [.photos])
    #expect(full.selections[.mail]?.resourceIDs == ["one"])
    #expect(full.level(.mail) == .search)
    #expect(full.level(.folders) == .off)
    #expect(full.level(.whatsapp) == .off)
    #expect(full.isValid)
    var next = policy
    try full.applyLocal(to: &next, harness: .codexCLI, identity: first, registering: false)
    #expect(next.local == policy.local)
    #expect(next.localContentSources == policy.localContentSources)
    #expect(next.folderBookmarks == policy.folderBookmarks)
    #expect(next.remote == policy.remote)
    for preset in [AssistantPermissionPreset.readOnly, .noSending] {
      let reduced = preset.sources(saved: saved, policy: policy, grant: nil)
      #expect(reduced.localPreviews.isEmpty)
      #expect(reduced.legacy == full.legacy)
    }
  }

  @Test func cloudGrantScopesAreACeiling() {
    let cloud = grant(receive: true)
    let sources: Set<MCPSource> = [.messages, .photos, .notes]
    let policy = MCPPolicySnapshot(local: sources, remote: sources, photoPreviewAllowed: true)
    let saved = AssistantDraft(grant: cloud, policy: policy)
    var plan = AssistantPermissionPlan(target: .remote(cloud), settings: AssistantMailSettings())
    plan.choose(.fullAccess, grant: cloud)
    #expect(!plan.send && plan.receive)
    let full = AssistantPermissionPreset.fullAccess.sources(
      saved: saved, policy: policy, grant: cloud)
    #expect(full.legacy == [.messages, .photos])
    #expect(!full.additionalApproval(for: cloud))
    for preset in [AssistantPermissionPreset.readOnly, .noSending] {
      let reduced = preset.sources(saved: saved, policy: policy, grant: cloud)
      #expect(reduced.legacy == [.messages])
      #expect(reduced.permitted(for: cloud, policy: policy))
    }
    plan.choose(nil, grant: cloud)
    #expect(plan.preset == nil)
    plan.send = true
    #expect(!plan.valid(for: full, grant: cloud))
  }

  @Test func staleDraftIsRejectedAndCloudFailureKeepsEarlierRestrictions() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer {
      try? FileManager.default.removeItem(at: root)
      defaults.removePersistentDomain(forName: suite)
    }
    let store = try AssistantMailStore(
      directory: root.appendingPathComponent("mail"), startsSuspended: true)
    let policy = MCPPolicyStore(fileURL: root.appendingPathComponent("permissions.json"))
    let initial = try policy.update {
      $0.local = [.messages]
      $0.remote = [.messages]
    }
    let model = RelayMCPViewModel(
      policyStore: policy,
      receiptStore: HarnessReceiptStore(fileURL: root.appendingPathComponent("receipts.json")),
      identityStore: DeviceIdentityStore(stateFileURL: root.appendingPathComponent("cloud.json")),
      cloudClient: MockCloudBridgeClient(), tccChecker: StaticTCCAuthorizationChecker(),
      userDefaults: defaults, mailStore: store)
    let cloud = grant(send: true, receive: true)
    let target = AssistantTarget.remote(cloud)
    model.cloudState.deviceId = cloud.deviceId
    model.cloudState.selectedSlot = 1
    model.grants = [cloud]
    let other = MCPAssistantIdentity.remote(deviceID: cloud.deviceId, grantID: "other")
    model.mailSettings = AssistantMailSettings(
      send: [cloud.identity], receive: [other],
      flows: [MessageDirection(sender: cloud.identity, recipient: other, enabled: true)])
    model.mailReady = true
    let draft = AssistantPermissionPreset.readOnly.sources(
      saved: AssistantDraft(), policy: initial, grant: cloud)
    var plan = AssistantPermissionPlan(target: target, settings: AssistantMailSettings())
    plan.choose(.readOnly, grant: cloud)
    let stale = await model.savePermissions(draft, target: target, original: initial, plan: plan)
    guard case .changed = stale else {
      Issue.record("Expected stale messaging settings")
      return
    }
    #expect(model.mailSettings.send.contains(cloud.identity))
    plan.original = model.mailSettings
    let result = await model.savePermissions(draft, target: target, original: initial, plan: plan)
    if case .saved = result { Issue.record("An unbound mock must not report a successful save") }
    #expect(model.mailSettings == plan.narrowed)
    #expect(!model.mailSettings.send.contains(cloud.identity))
    #expect(model.mailSettings.flows.first?.enabled == false)
  }
}

extension AssistantPermissionPresetTests {
  @Test func renderAssistantPresets() throws {
    guard let path = ProcessInfo.processInfo.environment["MR_ASSISTANT_MAIL_UI"] else { return }
    let directory = URL(fileURLWithPath: path, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer {
      try? FileManager.default.removeItem(at: root)
      defaults.removePersistentDomain(forName: suite)
    }
    let model = RelayMCPViewModel(
      policyStore: MCPPolicyStore(fileURL: root.appendingPathComponent("policy.json")),
      receiptStore: HarnessReceiptStore(fileURL: root.appendingPathComponent("receipts.json")),
      identityStore: DeviceIdentityStore(stateFileURL: root.appendingPathComponent("cloud.json")),
      cloudClient: MockCloudBridgeClient(), tccChecker: StaticTCCAuthorizationChecker(),
      userDefaults: defaults,
      mailStore: try AssistantMailStore(directory: root.appendingPathComponent("mail")))
    let sources: Set<MCPSource> = [.messages, .photos, .notes, .mail]
    model.policy = MCPPolicySnapshot(local: sources, remote: sources, photoPreviewAllowed: true)
    let cloud = AssistantTarget.remote(grant(send: true, receive: true))
    let savedCloud = AssistantDraft(grant: try #require(cloud.grant), policy: model.policy)
    var savedLocal = AssistantDraft()
    savedLocal.individualLocalAccess = true
    savedLocal.legacy = [.messages]
    var scenarios = AssistantPermissionPreset.allCases.map { ($0.rawValue, $0, cloud, savedCloud) }
    scenarios.append(("new-reads", .readOnly, .local(.codexCLI, first), savedLocal))
    _ = NSApplication.shared
    for (name, choice, target, saved) in scenarios {
      var plan = AssistantPermissionPlan(target: target, settings: AssistantMailSettings())
      plan.choose(choice, grant: target.grant)
      let draft = choice.sources(saved: saved, policy: model.policy, grant: target.grant)
      let controls = AssistantPermissionControls(
        mcpVM: model, target: target, original: model.policy, saved: saved, firstSource: nil,
        stillApproved: true, draft: .constant(draft), plan: .constant(plan))
      let dark = choice != .readOnly
      let frame = NSRect(x: 0, y: 0, width: 570, height: 440)
      let window = NSWindow(
        contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
      window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
      let host = NSHostingView(
        rootView: controls.padding(20)
          .frame(width: frame.width, height: frame.height, alignment: .topLeading)
          .background(Color(nsColor: .windowBackgroundColor))
          .environment(\.colorScheme, dark ? .dark : .light))
      window.contentView = host
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
      host.cacheDisplay(in: host.bounds, to: bitmap)
      let image = try #require(bitmap.representation(using: .png, properties: [:]))
      try image.write(
        to: directory.appendingPathComponent("preset-" + name + ".png"), options: .atomic
      )
    }
  }
}
