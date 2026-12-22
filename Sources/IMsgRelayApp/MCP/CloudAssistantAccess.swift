import Foundation
import RelayMCP
import RelayReadModel

/// Permission state belongs to a single connection. The tunnel can be online
/// while an assistant has no access, or while only some reads are approved.
struct CloudAssistantAccess {
  enum State: Equatable {
    case unavailable, expired, missingSelection, noSources, ready
  }

  let state: State
  let allowed: Set<MCPSource>
  let grant: CloudAuthorizedGrant
  let displayLabel: String
  private let policy: MCPPolicySnapshot

  init(
    grant: CloudAuthorizedGrant, policy: MCPPolicySnapshot, deviceID: String?, now: Date,
    nickname: String = ""
  ) {
    self.grant = grant
    displayLabel =
      nickname.isEmpty || nickname == grant.clientName
      ? grant.connectionLabel : nickname + " · " + grant.connectionLabel
    self.policy = policy
    guard let deviceID, !deviceID.isEmpty, grant.deviceId == deviceID,
      !grant.isRevoked, grant.revokedAt == nil
    else {
      state = .unavailable
      allowed = []
      return
    }
    guard grant.expiresAt > now else {
      state = .expired
      allowed = []
      return
    }
    let caller = grant.caller
    let allowed = grant.sources.filter {
      LiveScopedReaders.isSupportedInBuild($0) && policy.isAllowed(source: $0, for: caller)
    }
    self.allowed = allowed
    // A legacy request is a ceiling, not another step in setup. Only
    // permissions effective for this particular grant count as shared.
    if grant.sources.contains(where: {
      $0.isExpanded && LiveScopedReaders.isSupportedInBuild($0) && !allowed.contains($0)
        && policy.remote.contains($0) && policy.local.contains($0)
    }) {
      state = .missingSelection
    } else {
      let messaging =
        !grant.pendingApproval && (grant.allowsAssistantSend || grant.allowsAssistantReceive)
      state = allowed.isEmpty && !messaging ? .noSources : .ready
    }
  }

  var canEdit: Bool { state != .unavailable && state != .expired }

  func badge(bridge: String) -> String {
    switch state {
    case .unavailable: "Unavailable"
    case .expired: "Expired"
    case .missingSelection: "Missing selection"
    case .noSources: "No access"
    case .ready: bridge
    }
  }

  var guidance: String? {
    switch state {
    case .unavailable: "This connection is no longer available on this Mac."
    case .expired: "Use Copy AI Prompt to connect this assistant again."
    case .missingSelection:
      "Some saved locations are unavailable. Use Edit access to choose new ones."
    case .noSources: "Sharing is off. You can choose sources in Edit access."
    case .ready: nil
    }
  }

  var dateLabel: String {
    // Only this exact Cloud Bridge timestamp denotes an open-ended grant.
    if grant.expiresAt == Date(timeIntervalSince1970: 253_402_300_799) {
      switch state {
      case .unavailable: return "Unavailable"
      case .expired: return "Expired"
      case .ready, .noSources, .missingSelection: return "Until revoked"
      }
    }
    let date = grant.expiresAt.formatted(date: .abbreviated, time: .shortened)
    return state == .expired ? "Expired \(date)" : "Expires \(date)"
  }

  var messagingLabel: String? {
    guard canEdit, !grant.pendingApproval else { return nil }
    switch (grant.allowsAssistantSend, grant.allowsAssistantReceive) {
    case (true, true): return "Assistant messaging · Send and receive"
    case (true, false): return "Assistant messaging · Send only"
    case (false, true): return "Assistant messaging · Receive only"
    case (false, false): return nil
    }
  }

  var summary: String {
    guard canEdit else { return state == .expired ? dateLabel : "Unavailable" }
    let count = allowed.count == 1 ? "1 source" : "\(allowed.count) sources"
    let reads = allowed.isEmpty ? "No sources shared" : "Can read " + count
    return [messagingLabel, reads, dateLabel].compactMap { $0 }.joined(separator: " · ")
  }

  func matches(_ query: String) -> Bool {
    let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !search.isEmpty else { return true }
    return [displayLabel, summary, badge(bridge: ""), guidance ?? ""]
      .contains(where: { $0.localizedCaseInsensitiveContains(search) })
  }

  func status(for source: MCPSource) -> String {
    guard canEdit else { return badge(bridge: "") }
    guard LiveScopedReaders.isSupportedInBuild(source) else { return "Unavailable in this version" }
    if allowed.contains(source) {
      guard let selection = policy.effectiveSelection(for: grant.caller, source: source) else {
        return "Read only"
      }
      let level = selection.canReadContent ? "Full content" : "Search only"
      return "\(level) · \(selection.resourceIDs.count) selected"
    }
    guard policy.local.contains(source) else { return "Off on this Mac" }
    guard policy.remote.contains(source) else { return "Off in Cloud Bridge" }
    if source.isExpanded && grant.sources.contains(source) { return "Missing selection" }
    return "Off"
  }
}

extension RelayMCPViewModel {
  // Registration names are supplied by clients. Keep the independently displayed
  // callback origin and the authenticated device/client/grant IDs separate.
  func suggestedName(for request: CloudPairingRequest) -> String {
    let base: String
    switch request.origin {
    case "https://oauth-redirect.googleusercontent.com": base = "Gemini"
    case "https://chatgpt.com": base = "ChatGPT"
    case "https://claude.ai": base = "Claude"
    case "https://grok.com": base = "Grok"
    case "https://agent.meta.ai": base = "Muse"
    default:
      guard let hint = request.clientName?.trimmingCharacters(in: .whitespaces),
        hint != "Unnamed client", hint.count <= 32, hint.utf8.count <= 140,
        hint.range(of: #"\A[\p{L}\p{N}][\p{L}\p{M}\p{N} _-]*\z"#, options: .regularExpression)
          != nil
      else { return "" }
      base = hint
    }
    let used = Set(
      grants.filter { $0.deviceId == cloudState.deviceId }.map {
        let name = nickname(for: $0)
        return (name.isEmpty ? $0.clientName : name).lowercased()
      })
    var result = base
    var index = 2
    while used.contains(result.lowercased()) {
      let suffix = " " + String(index)
      result = String(base.prefix(32 - suffix.count)) + suffix
      index += 1
    }
    return result
  }

  func nickname(for grant: CloudAuthorizedGrant) -> String {
    environmentStore.nickname(for: grant, in: cloudBridgeEnvironment)
  }

  func renameConnection(_ grant: CloudAuthorizedGrant, to name: String) {
    guard grant.deviceId == cloudState.deviceId,
      grants.contains(where: {
        $0.identity == grant.identity && $0.clientId == grant.clientId
      })
    else { return }
    objectWillChange.send()
    environmentStore.setNickname(name, for: grant, in: cloudBridgeEnvironment)
    reconcileAssistantMail()
  }

  func assistantAccess(for grant: CloudAuthorizedGrant, at now: Date = Date())
    -> CloudAssistantAccess
  {
    CloudAssistantAccess(
      grant: grant, policy: policy, deviceID: cloudState.deviceId, now: now,
      nickname: nickname(for: grant))
  }

  func recoveryForMissingGrant(_ grant: CloudAuthorizedGrant) -> String? {
    guard assistantAccess(for: grant).canEdit,
      grants.contains(where: { $0.identity == grant.identity && $0.clientId == grant.clientId })
    else { return "This connection ended. Close this window and connect again in Cloud Bridge." }
    return nil
  }

  // The server need not push a change when an authorization reaches its end.
  // Wake the visible list and any open editor once per distinct deadline.
  func scheduleGrantExpiry() {
    grantExpiryTask?.cancel()
    grantExpiryTask = nil
    let now = Date()
    let deadlines = Set(grants.map(\.expiresAt).filter { $0 > now }).sorted()
    guard !deadlines.isEmpty, !isTornDown else { return }
    grantExpiryTask = Task { [weak self] in
      for deadline in deadlines {
        while deadline > Date() {
          do {
            try await Task.sleep(for: .seconds(min(86400, max(0, deadline.timeIntervalSinceNow))))
          } catch { return }
        }
        guard !Task.isCancelled, self?.isTornDown == false else { return }
        self?.reconcileAssistantMail()
        self?.objectWillChange.send()
      }
    }
  }
}
