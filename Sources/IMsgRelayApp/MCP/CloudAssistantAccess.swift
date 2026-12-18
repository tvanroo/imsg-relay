import Foundation
import RelayMCP
import RelayReadModel

/// Permission state belongs to a single connection. The tunnel can be online
/// while an assistant has no access, or while only some reads are approved.
struct CloudAssistantAccess {
  enum State: Equatable {
    case unavailable, expired, pending, missingSelection, noSources, ready
  }

  let state: State
  let allowed: Set<MCPSource>
  let grant: CloudAuthorizedGrant
  private let policy: MCPPolicySnapshot

  init(
    grant: CloudAuthorizedGrant, policy: MCPPolicySnapshot, deviceID: String?, now: Date
  ) {
    self.grant = grant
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
    if grant.pendingApproval {
      state = .pending
    } else if grant.sources.contains(where: {
      $0.isExpanded && LiveScopedReaders.isSupportedInBuild($0) && !allowed.contains($0)
        && policy.remote.contains($0) && policy.local.contains($0)
    }) {
      state = .missingSelection
    } else {
      let messaging = grant.allowsAssistantSend || grant.allowsAssistantReceive
      state = allowed.isEmpty && !messaging ? .noSources : .ready
    }
  }

  var canEdit: Bool { state != .unavailable && state != .expired }
  var needsReview: Bool { state == .pending || state == .missingSelection }

  func badge(bridge: String) -> String {
    switch state {
    case .unavailable: "Unavailable"
    case .expired: "Expired"
    case .pending, .missingSelection: "Needs review"
    case .noSources: "No access"
    case .ready: bridge
    }
  }

  var guidance: String? {
    switch state {
    case .unavailable: "This connection is no longer available on this Mac."
    case .expired: "Use Copy AI Prompt to connect this assistant again."
    case .pending: "Review the request and choose what this assistant can read."
    case .missingSelection: "Review access and choose which items to share again."
    case .noSources: "No sources are shared. Edit access to choose what to share."
    case .ready: nil
    }
  }

  var dateLabel: String {
    // Only this exact Cloud Bridge timestamp denotes an open-ended grant.
    if grant.expiresAt == Date(timeIntervalSince1970: 253_402_300_799) {
      switch state {
      case .unavailable: return "Unavailable"
      case .expired: return "Expired"
      case .ready, .noSources, .pending, .missingSelection: return "Until revoked"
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
    return [grant.connectionLabel, summary, badge(bridge: ""), guidance ?? ""]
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
    if source.isExpanded && grant.pendingApproval && grant.requestedSources.contains(source) {
      return "Pending"
    }
    guard policy.local.contains(source) else { return "Off on this Mac" }
    guard policy.remote.contains(source) else { return "Off in Cloud Bridge" }
    if source.isExpanded && grant.sources.contains(source) { return "Review selection" }
    return "Off"
  }
}

extension RelayMCPViewModel {
  func assistantAccess(for grant: CloudAuthorizedGrant, at now: Date = Date())
    -> CloudAssistantAccess
  {
    CloudAssistantAccess(grant: grant, policy: policy, deviceID: cloudState.deviceId, now: now)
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
