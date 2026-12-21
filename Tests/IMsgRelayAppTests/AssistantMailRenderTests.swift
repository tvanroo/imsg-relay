import AppKit
import RelayMCP
import RelayReadModel
import SwiftUI
import Testing

@testable import IMsgRelayApp

@MainActor
struct AssistantMailRenderTests {
  @Test func directionAndPermissions() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer {
      try? FileManager.default.removeItem(at: root)
      defaults.removePersistentDomain(forName: suite)
    }
    let store = try AssistantMailStore(
      directory: root.appendingPathComponent("mail"), startsSuspended: true)
    let model = RelayMCPViewModel(
      policyStore: MCPPolicyStore(fileURL: root.appendingPathComponent("policy.json")),
      receiptStore: HarnessReceiptStore(fileURL: root.appendingPathComponent("receipts.json")),
      identityStore: DeviceIdentityStore(stateFileURL: root.appendingPathComponent("cloud.json")),
      cloudClient: MockCloudBridgeClient(), tccChecker: StaticTCCAuthorizationChecker(),
      userDefaults: defaults, mailStore: store)
    try model.policy.enableIndividualLocalAccess()
    let sender = MCPAssistantIdentity.local(token: UUID().uuidString)
    let recipient = MCPAssistantIdentity.local(token: UUID().uuidString)
    for (harness, identity) in [(HarnessID.claudeDesktop, sender), (.codexCLI, recipient)] {
      model.policy.localAssistants[harness.rawValue] = identity
      model.harnessDetections.append(
        HarnessDetectionResult(
          harness: harness, status: .configured, targetPath: root,
          cliAvailable: true, appInstalled: true, assistantIdentity: identity))
    }
    let flow = MessageDirection(sender: sender, recipient: recipient, enabled: true)
    let selected = AssistantMailSettings(send: [sender], receive: [recipient], flows: [flow])
    let saved = await model.saveMail(selected, original: AssistantMailSettings())
    #expect(saved)
    let routes = try await store.routes()
    #expect(routes.map(\.sender) == [sender])
    #expect(model.assistantMailRows().first?.status == "On")
    let target = try #require(model.assistantRoleTargets["local/" + HarnessID.codexCLI.rawValue])
    let changed = await model.saveAssistantRole(target, "Travel planner")
    #expect(changed)
    let current = try #require(try await store.routes().first)
    #expect(current.id == routes.first?.id)
    #expect(current.recipientRole == "Travel planner")
    #expect(model.mailSettings.flows == selected.flows)
    #expect(
      model.mailSettings.send == selected.send && model.mailSettings.receive == selected.receive)
    let stale = await model.saveAssistantRole(target, "Stale role")
    #expect(!stale)
    let updatedTarget = try #require(model.assistantRoleTargets[target.connection.hubID])
    let cleared = await model.saveAssistantRole(updatedTarget, "")
    #expect(cleared && model.mailSettings == selected)
    if let path = ProcessInfo.processInfo.environment["MR_ASSISTANT_MAIL_UI"] {
      let directory = URL(fileURLWithPath: path, isDirectory: true)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      for dark in [false, true] {
        let setup = ConnectAssistantSheet(mcpVM: model, isPresented: .constant(true)) { _ in }
        let filename = dark ? "connect-dark.png" : "connect-light.png"
        try render(setup, dark: dark, to: directory.appendingPathComponent(filename))
      }
      let connection = try #require(model.messageConnections.first)
      for (id, name) in [(flow.id.uuidString, "flow"), (connection.hubID, "permissions")] {
        let view = AssistantMailEditor(vm: model, target: id) { _ in }
        try render(view, dark: false, to: directory.appendingPathComponent(name + "-light.png"))
        try render(view, dark: true, to: directory.appendingPathComponent(name + "-dark.png"))
      }
    }
    var stopped = selected
    stopped.setLimits(sender, sends: false, receives: false)
    let stoppedSaved = await model.saveMail(stopped, original: selected)
    #expect(stoppedSaved)
    let empty = try await store.routes()
    #expect(empty.isEmpty)
    #expect(model.assistantMailRows().first?.status == "Off")
  }

  @Test func cloudSetupScreens() throws {
    guard let path = ProcessInfo.processInfo.environment["MR_ASSISTANT_MAIL_UI"] else { return }
    let directory = URL(fileURLWithPath: path, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let policy = MCPPolicySnapshot(local: [.messages, .notes], remote: [.messages, .notes])
    var draft = DirectPairingDraft()
    draft.select(.messages, enabled: true, in: policy)
    let empty = DirectPairingDraft()
    func card(
      _ availability: CloudPromptAvailability, copied: Bool = false, expanded: Bool = false,
      destination: SetupDestination = .general
    ) -> some View {
      CloudPromptCard(
        availability: availability, policy: policy,
        direct: .constant(expanded ? draft : empty), expanded: .constant(expanded),
        preparing: false, busy: false, secondsRemaining: copied ? 418 : 0,
        copiedSummary: copied ? draft.summary : nil,
        copyIssue: nil, destination: .constant(destination),
        copyDirect: availability.isConnected ? {} : nil, copyURL: {},
        copyExistingURL: {}, generateAndCopyPrompt: {},
        startAnother: {}, history: { EmptyView() }
      )
    }
    for dark in [false, true] {
      let style = dark ? "dark" : "light"
      for target in [SetupDestination.gemini, .muse, .grok] {
        for copied in [false, true] {
          let stage = copied ? "copied" : "start"
          try render(
            card(.connected(trialEndsAt: nil), copied: copied, destination: target)
              .frame(width: 560).padding(16),
            dark: dark, size: NSSize(width: 592, height: copied ? 710 : 610),
            to: directory.appendingPathComponent("\(target.rawValue)-\(stage)-\(style).png"))
        }
      }
      try render(
        DotSetupFields(copyServerURL: {}, preparing: false).frame(width: 390).padding(18),
        dark: dark, size: NSSize(width: 430, height: 480),
        to: directory.appendingPathComponent("dot-setup-" + style + ".png"))
      let states = VStack(alignment: .leading, spacing: 14) {
        card(.inactive)
        card(.disconnected(trialEndsAt: nil))
        card(.connected(trialEndsAt: nil))
      }.padding(20)
      try render(
        states, dark: dark, to: directory.appendingPathComponent("cloud-setup-" + style + ".png"))
      let copied = VStack(alignment: .leading, spacing: 14) {
        card(.connected(trialEndsAt: nil), expanded: true)
        card(.connected(trialEndsAt: nil), copied: true)
      }.padding(20)
      try render(
        copied, dark: dark, to: directory.appendingPathComponent("cloud-copied-" + style + ".png"))
    }
  }

  @Test func roleSearchPreservesIdentityAndGuidanceAcrossOneHundredConnections() throws {
    let rows = (0..<100).map { index in
      HubRow(
        id: "cloud/\(index)", scope: .cloud, icon: "lock.icloud", tint: .teal,
        title: "Assistant", detail: "Read only", status: "Connected",
        target: EditorTarget(.cloudBridge, String(index)), guidance: "Check access")
    }
    let target = AssistantRoleTarget(
      connection: MessageConnection(
        id: .remote(deviceID: "example", grantID: "97"), hubID: "cloud/97", name: "Assistant",
        supportsSend: false, supportsReceive: true),
      role: "Fare checker")
    let roles = [target.connection.hubID: target]
    let result = AssistantDirectory.filtered(rows, scope: .all, query: " FARE ", roles: roles)
    #expect(result.map(\.id) == ["cloud/97"])
    #expect(result.first?.guidance == "Role · Fare checker\nCheck access")
    #expect(AssistantDirectory.filtered(rows, scope: .local, query: "fare", roles: roles).isEmpty)
    #expect(AssistantDirectory.filtered(rows, scope: .all, query: "fare").isEmpty)
    #expect(AssistantDirectory.filtered(rows, scope: .cloud, query: "", roles: roles).count == 100)
  }

  @Test func assistantDirectory() throws {
    let rows: [HubRow] = [
      .localAssistant(
        id: "local-test", name: "Local assistant", installed: true, sources: "Messages, Mail",
        flows: false),
      HubRow(
        id: "cloud/test", scope: .cloud, icon: "lock.icloud", tint: .teal,
        title: "Cloud assistant", detail: "Notes · Read only", status: "Connected",
        target: EditorTarget(.cloudBridge, "test")),
    ]
    #expect(
      AssistantDirectory.filtered(rows, scope: .cloud, query: "notEs").map(\.id) == ["cloud/test"])
    #expect(AssistantDirectory.filtered(rows, scope: .local, query: "Notes").isEmpty)
    #expect(AssistantDirectory.filtered(rows, scope: .all, query: " ").count == 2)
    guard let path = ProcessInfo.processInfo.environment["MR_ASSISTANT_MAIL_UI"] else { return }
    for dark in [false, true] {
      let target = AssistantRoleTarget(
        connection: MessageConnection(
          id: .remote(deviceID: "example", grantID: "test"), hubID: "cloud/test",
          name: "Cloud assistant", supportsSend: true, supportsReceive: true),
        role: "Travel planner")
      try render(
        AssistantRoleEditor(target: target, save: { _, _ in true }), dark: dark,
        to: URL(fileURLWithPath: path)
          .appendingPathComponent(dark ? "role-dark.png" : "role-light.png"))
      let directory = AssistantDirectory(
        rows: rows, messaging: ["cloud/test": "Off"],
        roles: ["cloud/test": target], saveRole: { _, _ in true },
        query: .constant(""), scope: .constant(.all), position: .constant(nil), open: { _ in })
      try render(
        directory, dark: dark,
        to: URL(fileURLWithPath: path)
          .appendingPathComponent(dark ? "assistants-dark.png" : "assistants-light.png"))
      let waiting = AssistantDirectory(
        rows: dark ? rows : [], messaging: [:],
        browserStep: BrowserPairingStep(slot: 1, expiresAt: Date().addingTimeInterval(120)),
        query: .constant(""), scope: .constant(.all), position: .constant(nil), open: { _ in })
      try render(
        waiting, dark: dark,
        to: URL(fileURLWithPath: path)
          .appendingPathComponent(dark ? "pairing-dark.png" : "pairing-light.png"))
    }
  }

  @Test func localNetworkStates() throws {
    guard let path = ProcessInfo.processInfo.environment["MR_ASSISTANT_MAIL_UI"] else { return }
    let id = UUID().uuidString
    let store = try #require(UserDefaults(suiteName: id))
    defer { store.removePersistentDomain(forName: id) }
    var check = LocalNetworkCheck(defaults: store)
    let initial = check
    _ = check.begin()
    check.finish(.granted)
    let restored = LocalNetworkCheck(defaults: store)
    _ = check.begin()
    check.finish(.unknown)
    let inconclusive = check
    _ = check.begin()
    check.finish(.denied)
    let denied = check
    for dark in [false, true] {
      let rows = VStack(alignment: .leading, spacing: 14) {
        ForEach([initial, restored, inconclusive, denied].indices, id: \.self) { index in
          LocalNetworkCheckRow(
            check: [initial, restored, inconclusive, denied][index], run: {}, settings: {})
          Divider()
        }
      }.padding().frame(width: dark ? 350 : 640)
      try render(
        rows, dark: dark,
        to: URL(fileURLWithPath: path)
          .appendingPathComponent(dark ? "lan-compact.png" : "lan.png"))
    }
  }

  private func render(_ view: some View, dark: Bool, size: NSSize? = nil, to url: URL) throws {
    _ = NSApplication.shared
    let frame = NSRect(origin: .zero, size: size ?? NSSize(width: dark ? 670 : 850, height: 720))
    let window = NSWindow(
      contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    let host = NSHostingView(
      rootView: view.frame(width: frame.width, height: frame.height)
        .background(Color(nsColor: .windowBackgroundColor))
        .environment(\.colorScheme, dark ? .dark : .light))
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    window.displayIfNeeded()
    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: bitmap)
    let image = try #require(bitmap.representation(using: .png, properties: [:]))
    try image.write(to: url, options: .atomic)
  }
}

extension PairingReviewTests {
  func renderApproval(_ panel: PairingReviewPanel, path: String) throws {
    let window = try #require(panel.window)
    let host = try #require(window.contentView)
    window.appearance = NSAppearance(named: .darkAqua)
    host.layoutSubtreeIfNeeded()
    window.displayIfNeeded()
    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: bitmap)
    let image = try #require(bitmap.representation(using: .png, properties: [:]))
    try image.write(to: URL(fileURLWithPath: path).appendingPathComponent("pairing.png"))
  }
}
