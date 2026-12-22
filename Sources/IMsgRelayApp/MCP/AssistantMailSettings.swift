import Foundation
import RelayCore
import RelayMCP
import RelayReadModel

struct MessageConnection: Identifiable, Equatable {
  let id: MCPAssistantIdentity
  let hubID: String
  let name: String
  let supportsSend: Bool
  let supportsReceive: Bool

  static let drafts = Self(
    id: .draftInbox, hubID: "drafts/on-mac", name: "Drafts on this Mac",
    supportsSend: false, supportsReceive: true)

  static func label(_ value: String, suffix: String) -> String {
    var title = ""
    for character in value
    where !character.unicodeScalars.contains(where: {
      CharacterSet.controlCharacters.union(.newlines).contains($0)
    }) {
      guard title.utf8.count + character.utf8.count + suffix.utf8.count <= 160 else { break }
      title.append(character)
    }
    return title + suffix
  }
}

struct MessageDirection: Identifiable, Codable, Equatable {
  var id = UUID()
  let sender: MCPAssistantIdentity
  let recipient: MCPAssistantIdentity
  var enabled: Bool
}

struct AssistantMailSettings: Equatable, Codable {
  var send: Set<MCPAssistantIdentity> = []
  var receive: Set<MCPAssistantIdentity> = []
  var flows: [MessageDirection] = []
  private(set) var roles: [MCPAssistantIdentity: String] = [:]

  /// Clearing is intentional. A malformed edit must never erase a valid role.
  mutating func setRole(_ value: String, for id: MCPAssistantIdentity) -> Bool {
    guard id != .draftInbox else { return false }
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
      roles.removeValue(forKey: id)
    } else {
      guard let role = AssistantMailRole.normalized(trimmed) else { return false }
      roles[id] = role
    }
    return true
  }

  func summary(_ id: MCPAssistantIdentity) -> String {
    switch (send.contains(id), receive.contains(id)) {
    case (true, true): "Send and receive"
    case (true, false): "Send only"
    case (false, true): "Receive only"
    case (false, false): "Off"
    }
  }

  mutating func setLimits(_ id: MCPAssistantIdentity, sends: Bool, receives: Bool) {
    if sends { send.insert(id) } else { send.remove(id) }
    if receives { receive.insert(id) } else { receive.remove(id) }
    for i in flows.indices {
      if (!sends && flows[i].sender == id) || (!receives && flows[i].recipient == id) {
        flows[i].enabled = false
      }
    }
  }

  mutating func prune(keeping known: Set<MCPAssistantIdentity>) {
    roles = roles.filter { known.contains($0.key) && $0.key != .draftInbox }
    send.formIntersection(known)
    receive.formIntersection(known)
    flows.removeAll { !known.contains($0.sender) || !known.contains($0.recipient) }
  }

  func permitted(_ flow: MessageDirection, in connections: [MessageConnection]) -> Bool {
    flow.sender != .draftInbox && flow.sender != flow.recipient && send.contains(flow.sender)
      && (flow.recipient == .draftInbox || receive.contains(flow.recipient))
      && connections.contains { $0.id == flow.sender && $0.supportsSend }
      && connections.contains { $0.id == flow.recipient && $0.supportsReceive }
  }

  /// Keep temporarily offline routes queued without exposing them to either assistant.
  /// A confirmed disconnect removes the direction and its pending notes permanently.
  mutating func deliveryPlan(
    connections: [MessageConnection], local: Set<MCPAssistantIdentity>,
    awaitingCloud: Bool, online: Bool
  ) -> (routes: [AssistantMailRoute], paused: Set<MCPAssistantIdentity>) {
    var known = local.union(connections.map(\.id))
    if awaitingCloud {
      known.formUnion(send.union(receive).filter(\.isRemote))
      // A role can be assigned before any messaging permissions or flows exist.
      known.formUnion(roles.keys.filter(\.isRemote))
      // Disabled directions can outlive both permission switches.
      for flow in flows {
        if flow.sender.isRemote { known.insert(flow.sender) }
        if flow.recipient.isRemote { known.insert(flow.recipient) }
      }
    }
    prune(keeping: known)
    var endpoints = connections
    let missing = send.union(receive).subtracting(endpoints.map(\.id))
    for id in missing {
      endpoints.append(
        MessageConnection(
          id: id, hubID: "", name: "Unavailable assistant", supportsSend: true,
          supportsReceive: true))
    }
    var paused = missing
    if !online { paused.formUnion(known.filter(\.isRemote)) }
    return (activeRoutes(in: endpoints), paused)
  }

  var needsCloud: Bool {
    flows.contains { $0.enabled && ($0.sender.isRemote || $0.recipient.isRemote) }
  }

  func activeRoutes(in connections: [MessageConnection]) -> [AssistantMailRoute] {
    flows.compactMap { flow in
      guard flow.enabled, permitted(flow, in: connections),
        let from = connections.first(where: { $0.id == flow.sender }),
        let to = connections.first(where: { $0.id == flow.recipient })
      else { return nil }
      return AssistantMailRoute(
        sender: from.id, senderName: from.name, recipient: to.id, recipientName: to.name,
        senderRole: roles[from.id], recipientRole: roles[to.id])
    }
  }
}

extension AssistantMailSettings {
  init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    send = try values.decode(Set<MCPAssistantIdentity>.self, forKey: .send)
    receive = try values.decode(Set<MCPAssistantIdentity>.self, forKey: .receive)
    flows = try values.decode([MessageDirection].self, forKey: .flows)
    // Older configurations have no role metadata. Keep the separately validated
    // permission switches even if optional metadata is absent or damaged.
    if let stored = try? values.decode([MCPAssistantIdentity: String].self, forKey: .roles) {
      for (id, value) in stored { _ = setRole(value, for: id) }
    }
  }
}

extension RelayMCPViewModel {
  var messageConnections: [MessageConnection] {
    var items: [MessageConnection] = []
    if policy.usesIndividualLocalAccess {
      for detection in harnessDetections {
        let harness = detection.harness
        guard let identity = localIdentity(for: harness),
          policy.localAssistants.values.filter({ $0 == identity }).count == 1
        else { continue }
        items.append(
          MessageConnection(
            id: identity, hubID: "local/" + harness.rawValue,
            name: harness.displayName + " · Local", supportsSend: true, supportsReceive: true))
      }
    }
    guard let device = cloudState.deviceId, !isUsingMockCloudClient else {
      return items + [.drafts]
    }
    let now = Date()
    for grant in grants where grant.isActive(on: device, at: now) {
      let nickname = nickname(for: grant)
      let suffix = grant.grantId.suffix(8)
      let unique = grants.filter { $0.grantId.hasSuffix(suffix) }.count == 1
      let label = " · Cloud " + (unique ? String(suffix) : grant.grantId)
      let ready =
        grant.catalogRevision == MCPCatalogRevision.expanded.rawValue
        && !grant.pendingApproval && grant.grantRevision > 0
      items.append(
        MessageConnection(
          id: grant.identity, hubID: "cloud/" + grant.grantId,
          name: MessageConnection.label(
            nickname.isEmpty ? grant.clientName : nickname, suffix: label),
          supportsSend: ready && grant.allowsAssistantSend,
          supportsReceive: ready && grant.allowsAssistantReceive))
    }
    return items + [.drafts]
  }

  func prepareAssistantMail() {
    guard let defaults = mailDefaults, assistantMail != nil else { return }
    if let data = defaults.data(forKey: Self.mailKey) {
      guard let saved = try? JSONDecoder().decode(AssistantMailSettings.self, from: data) else {
        mailIssue = "Messaging is paused. Review your assistant settings and save them again."
        return
      }
      mailSettings = saved
    }
    Task { [weak self] in
      guard let self else { return }
      await self.refreshHarnesses()
      self.mailReady = true
      self.reconcileAssistantMail()
    }
  }

  private static var mailKey: String { "assistantMessaging.v1" }

  var mailCloudOnline: Bool {
    shouldRunCloudTunnel && isTunnelConnected && mailCloudConfirmed && remoteStatus != nil
  }

  private func monitorMailGrants() {
    guard isTunnelConnected, mailSettings.needsCloud, shouldRunCloudTunnel else {
      mailGrantCheck?.cancel()
      mailGrantCheck = nil
      mailGrantExpiry?.cancel()
      mailGrantExpiry = nil
      mailCloudConfirmed = false
      return
    }
    guard mailGrantCheck == nil else { return }
    mailGrantCheck = Task { [weak self] in
      while !Task.isCancelled {
        guard let delay = await self?.checkMailGrants() else { return }
        do { try await Task.sleep(for: .seconds(delay)) } catch { return }
      }
    }
  }

  // Independent of the poll loop so a slow, stalled or busy service cannot extend a grant.
  func confirmMailGrants() {
    // At launch the first confirmed list can match the initial empty list, so
    // grants.didSet skips reconciliation. Roles can exist without a live flow.
    if remoteStatus != nil, grants.isEmpty, mailSettings.roles.keys.contains(where: \.isRemote) {
      reconcileAssistantMail()
    }
    guard mailReady, isTunnelConnected, shouldRunCloudTunnel, mailSettings.needsCloud else {
      return
    }
    mailGrantExpiry?.cancel()
    mailGrantExpiry = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(90)) } catch { return }
      guard !Task.isCancelled, let self, self.mailCloudConfirmed else { return }
      self.mailCloudConfirmed = false
      self.reconcileAssistantMail()
    }
    if !mailCloudConfirmed {
      mailCloudConfirmed = true
      reconcileAssistantMail()
    }
  }

  private func checkMailGrants() async -> Int {
    guard !isTornDown, !isCloudBusy, cloudStatusRequest == nil, !activatingCloud,
      !isEndingTrial, isTunnelConnected, !cloudAccessSync.busy
    else { return 10 }
    await refreshMailConfirmation { await self.refreshCloudStatus() }
    return 60
  }

  func refreshMailConfirmation(_ refresh: () async -> Bool) async {
    // An overlapping foreground refresh can replace the poll and install a new
    // expiry. A late failure belongs only to the confirmation it started with.
    let expiry = mailGrantExpiry
    if !(await refresh()), !Task.isCancelled, mailCloudConfirmed, expiry == mailGrantExpiry {
      mailCloudConfirmed = false
      reconcileAssistantMail()
    }
  }

  func reconcileAssistantMail() {
    guard mailReady, let store = assistantMail, !isTornDown else { return }
    let connections = messageConnections
    var updated = mailSettings
    let local = policy.usesIndividualLocalAccess ? Set(policy.localAssistants.values) : []
    let plan = updated.deliveryPlan(
      connections: connections, local: local,
      awaitingCloud: remoteStatus == nil && isCloudDeviceBound && !trialShutdownRequired,
      online: mailCloudOnline)
    if updated != mailSettings {
      mailSettings = updated
      mailDefaults?.set(try? JSONEncoder().encode(updated), forKey: Self.mailKey)
    }
    monitorMailGrants()
    let previous = mailUpdate
    let current = UUID()
    mailGeneration = current
    mailBusy = true
    mailUpdate = Task { [weak self] in
      await previous?.value
      guard let self, !self.isTornDown else { return }
      do {
        _ = try await store.reconcile(plan.routes, paused: plan.paused)
        self.mailIssue = nil
      } catch {
        self.mailIssue = "Messaging is paused. Check available storage and try again."
      }
      if self.mailGeneration == current {
        self.mailBusy = false
        self.mailUpdate = nil
      }
    }
  }

  func saveMail(_ draft: AssistantMailSettings, original: AssistantMailSettings) async -> Bool {
    guard let defaults = mailDefaults, assistantMail != nil, !isTornDown,
      !mailBusy, original == mailSettings, let data = try? JSONEncoder().encode(draft)
    else { return false }
    defaults.set(data, forKey: Self.mailKey)
    mailSettings = draft
    mailReady = true
    reconcileAssistantMail()
    await mailUpdate?.value
    return mailIssue == nil && mailSettings == draft
  }
}
