import Foundation
import RelayReadModel

/// An in-flight write can outlast a tunnel or policy change. Invalidate
/// synchronously so the store can recheck at the final file replacement.
final class MCPMailSession: @unchecked Sendable {
  private let lock = NSLock()
  private var active = true

  func invalidate() { lock.withLock { active = false } }
  var isActive: Bool { lock.withLock { active } }
}

/// The bridge supplies signed scope per call. Local sessions must still be
/// individually registered. Neither side can select its identity in arguments.
struct MCPMailAccess: Sendable {
  private let store: AssistantMailStore
  private let policy: MCPPolicyStore
  private var cloud: CloudCallPermissions?
  private var sessionIsCurrent: @Sendable () -> Bool = { true }

  init?(store: AssistantMailStore?, policy: MCPPolicyStore?) {
    guard let store, let policy else { return nil }
    self.store = store
    self.policy = policy
  }

  func scoped(
    to permissions: CloudCallPermissions, sessionIsCurrent: @escaping @Sendable () -> Bool
  ) -> Self? {
    guard permissions.caller.isRemote, permissions.canSendMail || permissions.canReceiveMail else {
      return nil
    }
    var copy = self
    copy.cloud = permissions
    copy.sessionIsCurrent = sessionIsCurrent
    return copy
  }

  private struct Access: Sendable {
    let identity: MCPAssistantIdentity
    let outgoing: [AssistantMailRoute]
    let incoming: [AssistantMailRoute]
  }

  private func access(for caller: MCPCallerKind) async throws -> Access {
    guard let identity = caller.individualAssistantIdentity,
      caller.isRemote ? cloud?.caller == caller : cloud == nil
    else { throw AssistantMailError.denied }
    let routes = try await store.routes()
    let snapshot = policy.freshSnapshot()
    guard isCurrent(snapshot) else { throw AssistantMailError.denied }
    let permitted = routes.filter {
      snapshot.allowsMailEndpoint($0.sender) && snapshot.allowsMailEndpoint($0.recipient)
    }
    return Access(
      identity: identity,
      outgoing: cloud?.canSendMail == false ? [] : permitted.filter { $0.sender == identity },
      incoming: cloud?.canReceiveMail == false ? [] : permitted.filter { $0.recipient == identity })
  }

  var routeGeneration: UInt64 { get async { await store.routeGeneration } }

  func visibleRoutes(for caller: MCPCallerKind) async -> Set<UUID> {
    guard let access = try? await access(for: caller) else { return [] }
    return Set((access.outgoing + access.incoming).map(\.id))
  }

  func descriptors(for caller: MCPCallerKind) async -> [MCPJSONValue] {
    guard let access = try? await access(for: caller) else { return [] }
    return MCPAssistantMailTool.allCases.compactMap { tool in
      let routes = tool.outgoing ? access.outgoing : access.incoming
      return routes.isEmpty ? nil : tool.descriptor
    }
  }

  private func isCurrent(_ snapshot: MCPPolicySnapshot) -> Bool {
    guard !policy.lastLoadWasCorrupt else { return false }
    guard let cloud else { return true }
    guard sessionIsCurrent(), let identity = cloud.caller.individualAssistantIdentity else {
      return false
    }
    // A messaging-only grant may have no local data-source selections.
    if let revision = snapshot.grantRevision(for: identity), revision > cloud.caller.grantRevision {
      return false
    }
    return true
  }

  private func canCommit(_ route: AssistantMailRoute) -> Bool {
    let snapshot = policy.freshSnapshot()
    return isCurrent(snapshot) && snapshot.allowsMailEndpoint(route.sender)
      && snapshot.allowsMailEndpoint(route.recipient)
      && (MCPReadBudget.deadline.map { ContinuousClock.now < $0 } ?? true)
  }

  func execute(_ request: MCPAssistantMailTool.Request, caller: MCPCallerKind) async throws
    -> MCPJSONValue
  {
    let access = try await access(for: caller)
    try Task.checkCancellation()
    switch request {
    case .routes:
      guard !access.outgoing.isEmpty else { throw AssistantMailError.denied }
      MCPReadBudget.checks?.requireInput {
        guard try await self.access(for: caller).outgoing == access.outgoing else {
          throw MCPErrorPayload.consentChanged()
        }
      }
      return Self.response(
        key: "routes", items: access.outgoing.map(Self.route),
        roles: access.outgoing.compactMap(\.senderRole))
    case .send(let route, let requestID, let text):
      guard access.outgoing.contains(where: { $0.id == route }) else {
        throw AssistantMailError.denied
      }
      let id = try await store.send(
        from: access.identity, routeID: route, requestID: requestID, text: text
      ) {
        access.outgoing.contains($0) && self.canCommit($0)
      }
      return .object(["messageID": .string(id.uuidString.lowercased())])
    case .inbox:
      guard !access.incoming.isEmpty else { throw AssistantMailError.denied }
      let messages = try await store.inbox(for: access.identity)
      let allowed = Set(access.incoming.map(\.id))
      guard messages.allSatisfy({ allowed.contains($0.routeID) }) else {
        throw AssistantMailError.denied
      }
      // A note can be acknowledged, expire or lose its route while waiting
      // for the pipe or tunnel. Never return a stale copy in that case.
      MCPReadBudget.checks?.requireInput {
        guard try await self.access(for: caller).incoming == access.incoming else {
          throw MCPErrorPayload.consentChanged()
        }
        try await store.verifyInbox(for: access.identity, messages: messages)
      }
      return Self.response(
        key: "messages", items: messages.map(Self.message),
        roles: access.incoming.compactMap(\.recipientRole))
    case .ack(let id):
      guard !access.incoming.isEmpty else { throw AssistantMailError.denied }
      try await store.acknowledge(for: access.identity, messageID: id) {
        access.incoming.contains($0) && self.canCommit($0)
      }
      return .object(["acknowledged": .bool(true)])
    }
  }

  // Only derive reminders from the caller's current, permitted directions.
  // Inconsistent settings should not pick one role arbitrarily.
  private static func response(key: String, items: [MCPJSONValue], roles: [String]) -> MCPJSONValue
  {
    var output: [String: MCPJSONValue] = [key: .array(items)]
    if let role = roles.first, roles.allSatisfy({ $0 == role }) {
      output["myRole"] = .string(role)
    }
    return .object(output)
  }

  private static func route(_ route: AssistantMailRoute) -> MCPJSONValue {
    var fields: [String: MCPJSONValue] = [
      "routeID": .string(route.id.uuidString.lowercased()),
      "recipientName": .string(route.recipientName),
    ]
    fields["recipientRole"] = route.recipientRole.map(MCPJSONValue.string)
    return .object(fields)
  }

  private static func message(_ message: AssistantMailMessage) -> MCPJSONValue {
    var fields: [String: MCPJSONValue] = [
      "messageID": .string(message.id.uuidString.lowercased()),
      "senderName": .string(message.senderName),
      "text": .string(message.text),
      "createdAt": .int(Int64(message.createdAt.timeIntervalSince1970)),
      "expiresAt": .int(Int64(message.expiresAt.timeIntervalSince1970)),
    ]
    fields["senderRole"] = message.senderRole.map(MCPJSONValue.string)
    return .object(fields)
  }
}
