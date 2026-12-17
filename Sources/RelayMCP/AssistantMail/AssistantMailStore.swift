import CryptoKit
import Foundation
import RelayReadModel

public enum AssistantMailError: Error, Equatable, Sendable {
  case denied, invalidInput, conflict, full, unavailable
}

/// Optional, owner-written context for an assistant. A role grants no authority.
public enum AssistantMailRole {
  public static func normalized(_ value: String) -> String? {
    let role = value.trimmingCharacters(in: .whitespacesAndNewlines)
    // Foundation controlCharacters includes Unicode format controls, including
    // bidi overrides and isolates. newlines also covers line/paragraph separators.
    guard !role.isEmpty, role.utf8.count <= 160,
      role.rangeOfCharacter(from: CharacterSet.controlCharacters.union(.newlines)) == nil
    else { return nil }
    return role
  }
}

/// A credential identifies an endpoint. Labels are display-only and can repeat.
/// Route IDs are minted here, never taken from a client or a restored UI draft.
public struct AssistantMailRoute: Identifiable, Equatable, Sendable, Codable {
  public let id: UUID
  public let sender: MCPAssistantIdentity
  public let senderName: String
  public let recipient: MCPAssistantIdentity
  public let recipientName: String
  public let senderRole: String?
  public let recipientRole: String?

  public init(
    sender: MCPAssistantIdentity, senderName: String,
    recipient: MCPAssistantIdentity, recipientName: String,
    senderRole: String? = nil, recipientRole: String? = nil
  ) {
    self.init(
      id: UUID(), sender: sender, senderName: senderName, recipient: recipient,
      recipientName: recipientName, senderRole: senderRole, recipientRole: recipientRole)
  }

  fileprivate init(
    id: UUID, sender: MCPAssistantIdentity, senderName: String,
    recipient: MCPAssistantIdentity, recipientName: String,
    senderRole: String? = nil, recipientRole: String? = nil
  ) {
    self.id = id
    self.sender = sender
    self.senderName = senderName
    self.recipient = recipient
    self.recipientName = recipientName
    self.senderRole = senderRole.flatMap(AssistantMailRole.normalized)
    self.recipientRole =
      recipient == .draftInbox ? nil : recipientRole.flatMap(AssistantMailRole.normalized)
  }

  public init(from decoder: Decoder) throws {
    let fields = try decoder.container(keyedBy: CodingKeys.self)
    try self.init(
      id: fields.decode(UUID.self, forKey: .id),
      sender: fields.decode(MCPAssistantIdentity.self, forKey: .sender),
      senderName: fields.decode(String.self, forKey: .senderName),
      recipient: fields.decode(MCPAssistantIdentity.self, forKey: .recipient),
      recipientName: fields.decode(String.self, forKey: .recipientName),
      senderRole: fields.decodeIfPresent(String.self, forKey: .senderRole),
      recipientRole: fields.decodeIfPresent(String.self, forKey: .recipientRole))
  }

  fileprivate func matches(_ other: AssistantMailRoute) -> Bool {
    sender == other.sender && recipient == other.recipient
  }
}

public struct AssistantMailMessage: Identifiable, Equatable, Sendable, Codable {
  public let id: UUID
  public let routeID: UUID
  public let senderName: String
  public let senderRole: String?
  public let text: String
  public let createdAt: Date
  public let expiresAt: Date
}

public actor AssistantMailStore {
  public static let maximumRoutes = 128
  public static let maximumNameBytes = 160
  public static let maximumTextBytes = 2048
  public static let maximumInbox = 10
  private static let lifetime: TimeInterval = 24 * 60 * 60

  /// After acknowledgement only the bounded retry record remains until expiry.
  private struct Delivery: Codable {
    let id: UUID
    let routeID: UUID
    let requestID: UUID
    let digest: Data
    let createdAt: Date
    let expiresAt: Date
    var text: String?
  }

  private struct Snapshot: Codable {
    let version: Int
    var routes: [AssistantMailRoute]
    var deliveries: [Delivery]
    // A temporary loss of connectivity blocks both directions without deleting mail.
    // Persist the pause so a second reader or restart cannot bypass it.
    var pausedRouteIDs: Set<UUID>?

    func isAvailable(_ route: AssistantMailRoute) -> Bool {
      pausedRouteIDs?.contains(route.id) != true
    }

    init() {
      self.version = 1
      self.routes = []
      self.deliveries = []
    }

    mutating func trim(at now: Date) {
      let active = Set(routes.map(\.id))
      pausedRouteIDs?.formIntersection(active)
      deliveries.removeAll { $0.expiresAt <= now || !active.contains($0.routeID) }
    }

    func message(_ delivery: Delivery, for identity: MCPAssistantIdentity) -> AssistantMailMessage?
    {
      guard let text = delivery.text,
        let route = routes.first(where: {
          $0.id == delivery.routeID && $0.recipient == identity && isAvailable($0)
        })
      else { return nil }
      return AssistantMailMessage(
        id: delivery.id, routeID: route.id, senderName: route.senderName,
        senderRole: route.senderRole, text: text,
        createdAt: delivery.createdAt, expiresAt: delivery.expiresAt)
    }
  }

  private let disk: AssistantMailDisk
  private let clock: @Sendable () -> Date
  // An in-process hint only. Authorization still checks the current routes on disk.
  private(set) var routeGeneration: UInt64 = 0
  private var suspended: Bool
  private var cleanup: Task<Void, Never>?
  private var scheduled: Date?

  public init(directory: URL, startsSuspended: Bool = false) throws {
    try self.init(directory: directory, startsSuspended: startsSuspended, clock: { Date() })
  }

  init(
    directory: URL, startsSuspended: Bool = false,
    clock: @escaping @Sendable () -> Date
  ) throws {
    let disk = try AssistantMailDisk(directory)
    let nextExpiry = try disk.transaction(initial: Snapshot()) { state in
      guard state.version == 1 else { throw AssistantMailError.unavailable }
      let count = state.deliveries.count
      state.trim(at: clock())
      return (state.deliveries.map(\.expiresAt).min(), count != state.deliveries.count)
    }
    self.disk = disk
    self.clock = clock
    self.suspended = startsSuspended
    // The transaction already pruned expired mail. A second asynchronous sweep
    // would compete with the first caller for the nonblocking directory lock.
    if let nextExpiry {
      Task { [weak self] in await self?.schedule(nextExpiry, initial: true) }
    }
  }

  deinit {
    cleanup?.cancel()
  }

  private func schedule(_ deadline: Date?, initial: Bool = false) {
    if initial, scheduled != nil { return }
    guard deadline != scheduled else { return }
    scheduled = deadline
    cleanup?.cancel()
    guard let deadline else { return }
    let delay = min(Self.lifetime, max(0.1, deadline.timeIntervalSince(clock())))
    cleanup = Task { [weak self] in
      do {
        try await Task.sleep(for: .seconds(delay))
        guard !Task.isCancelled else { return }
        await self?.sweep()
      } catch {}
    }
  }

  private func sweep() {
    scheduled = nil
    do {
      try pruneExpired()
    } catch {
      schedule(clock().addingTimeInterval(60))
    }
  }

  private func update<T>(
    admin: Bool = false, beforeCommit: () throws -> Void = {},
    _ change: (inout Snapshot, Date) throws -> (T, Bool)
  ) throws -> T {
    guard admin || !suspended else { throw AssistantMailError.denied }
    let (value, next) = try disk.transaction(initial: Snapshot(), beforeCommit: beforeCommit) {
      state in
      guard state.version == 1 else { throw AssistantMailError.unavailable }
      let now = clock()
      let count = state.deliveries.count
      state.trim(at: now)
      let (value, changed) = try change(&state, now)
      if changed { state.trim(at: now) }
      return (
        (value, state.deliveries.map(\.expiresAt).min()), changed || count != state.deliveries.count
      )
    }
    schedule(next)
    return value
  }

  public func suspend() {
    defer { routeGeneration &+= 1 }
    suspended = true
  }

  public func pruneExpired() throws {
    try update(admin: true) { _, _ in ((), false) }
  }

  public func routes() throws -> [AssistantMailRoute] {
    try update { state, _ in (state.routes.filter(state.isAvailable), false) }
  }

  private static func label(_ raw: String) throws -> String {
    let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty, name.utf8.count <= maximumNameBytes,
      name.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
    else { throw AssistantMailError.invalidInput }
    return name
  }

  private static func validated(
    _ route: AssistantMailRoute, existing: [AssistantMailRoute]
  ) throws -> AssistantMailRoute {
    guard route.sender != .draftInbox, route.sender != route.recipient else {
      throw AssistantMailError.invalidInput
    }
    let id = existing.first(where: { $0.matches(route) })?.id ?? UUID()
    return try AssistantMailRoute(
      id: id, sender: route.sender, senderName: label(route.senderName),
      recipient: route.recipient, recipientName: label(route.recipientName),
      senderRole: route.senderRole, recipientRole: route.recipientRole)
  }

  /// Replace the active set atomically. A failed reconciliation keeps MCP access closed.
  @discardableResult
  public func reconcile(
    _ routes: [AssistantMailRoute], paused: Set<MCPAssistantIdentity> = []
  ) throws -> [AssistantMailRoute] {
    defer { routeGeneration &+= 1 }
    suspended = true
    guard routes.count <= Self.maximumRoutes else { throw AssistantMailError.full }
    let applied = try update(admin: true) { state, _ in
      var new: [AssistantMailRoute] = []
      for route in routes {
        guard !new.contains(where: { $0.matches(route) }) else { throw AssistantMailError.conflict }
        new.append(try Self.validated(route, existing: state.routes))
      }
      let pausedIDs = Set(
        new.filter {
          paused.contains($0.sender) || paused.contains($0.recipient)
        }.map(\.id))
      let changed = state.routes != new || (state.pausedRouteIDs ?? []) != pausedIDs
      state.pausedRouteIDs = pausedIDs
      state.routes = new
      return (new, changed)
    }
    suspended = false
    return applied
  }

  @discardableResult
  public func enable(
    sender: MCPAssistantIdentity, senderName: String, recipient: MCPAssistantIdentity,
    recipientName: String, senderRole: String? = nil, recipientRole: String? = nil
  ) throws -> AssistantMailRoute {
    defer { routeGeneration &+= 1 }
    let draft = AssistantMailRoute(
      sender: sender, senderName: senderName, recipient: recipient, recipientName: recipientName,
      senderRole: senderRole, recipientRole: recipientRole)
    return try update { state, _ in
      let route = try Self.validated(draft, existing: state.routes)
      if let index = state.routes.firstIndex(where: { $0.id == route.id }) {
        state.routes[index] = route
      } else {
        guard state.routes.count < Self.maximumRoutes else { throw AssistantMailError.full }
        state.routes.append(route)
      }
      return (route, true)
    }
  }

  private func remove(where predicate: (AssistantMailRoute) -> Bool) throws {
    defer { routeGeneration &+= 1 }
    do {
      try update(admin: true) { state, _ in
        let count = state.routes.count
        state.routes.removeAll(where: predicate)
        return ((), state.routes.count != count)
      }
    } catch {
      suspended = true
      throw error
    }
  }

  public func disable(routeID: UUID) throws {
    try remove { $0.id == routeID }
  }

  public func revoke(_ identity: MCPAssistantIdentity) throws {
    try remove { $0.sender == identity || $0.recipient == identity }
  }

  public func retainOnly(_ identities: Set<MCPAssistantIdentity>) throws {
    try remove { !identities.contains($0.sender) || !identities.contains($0.recipient) }
  }
}

extension AssistantMailStore {
  public func outgoing(for identity: MCPAssistantIdentity) throws -> [AssistantMailRoute] {
    try update { state, _ in
      (state.routes.filter { $0.sender == identity && state.isAvailable($0) }, false)
    }
  }

  private func authorizeCommit(
    _ route: AssistantMailRoute?, authorize: @Sendable (AssistantMailRoute) -> Bool
  ) throws {
    guard let route, authorize(route), !Task.isCancelled else { throw AssistantMailError.denied }
  }

  @discardableResult
  public func send(
    from identity: MCPAssistantIdentity, routeID: UUID, requestID: UUID, text: String,
    authorize: @Sendable (AssistantMailRoute) -> Bool = { _ in true }
  ) throws -> UUID {
    guard text.utf8.count <= Self.maximumTextBytes,
      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      !text.utf8.contains(0)
    else { throw AssistantMailError.invalidInput }
    var approved: AssistantMailRoute?
    return try update(
      beforeCommit: { try self.authorizeCommit(approved, authorize: authorize) },
      {
        state, now in
        guard let route = state.routes.first(where: { $0.id == routeID && $0.sender == identity }),
          state.isAvailable(route), authorize(route), !Task.isCancelled
        else { throw AssistantMailError.denied }
        approved = route
        let digest = Data(SHA256.hash(data: Data((requestID.uuidString + text).utf8)))
        if let previous = state.deliveries.first(where: {
          $0.routeID == routeID && $0.requestID == requestID
        }) {
          guard previous.digest == digest else { throw AssistantMailError.conflict }
          return (previous.id, false)
        }
        guard state.deliveries.count < 512,
          state.deliveries.lazy.filter({ $0.routeID == routeID }).count < 100
        else { throw AssistantMailError.full }
        let id = UUID()
        state.deliveries.append(
          Delivery(
            id: id, routeID: routeID, requestID: requestID, digest: digest,
            createdAt: now, expiresAt: now.addingTimeInterval(Self.lifetime), text: text))
        return (id, true)
      })
  }

  /// Filter by the authenticated route before applying the page limit.
  package func drafts(from sender: MCPAssistantIdentity) throws -> [AssistantMailMessage] {
    try update { state, _ in
      let routes = Set(
        state.routes.filter {
          $0.sender == sender && $0.recipient == .draftInbox && state.isAvailable($0)
        }.map(\.id))
      let items = state.deliveries.filter { routes.contains($0.routeID) }.compactMap {
        state.message($0, for: .draftInbox)
      }
      return (Array(items.prefix(Self.maximumInbox)), false)
    }
  }

  public func inbox(for identity: MCPAssistantIdentity, limit: Int = 10) throws
    -> [AssistantMailMessage]
  {
    guard (1...Self.maximumInbox).contains(limit) else { throw AssistantMailError.invalidInput }
    return try update { state, _ in
      let messages = state.deliveries.compactMap { state.message($0, for: identity) }
      return (Array(messages.prefix(limit)), false)
    }
  }

  public func verifyInbox(for identity: MCPAssistantIdentity, messages: [AssistantMailMessage])
    throws
  {
    try update { state, _ in
      for message in messages {
        guard let item = state.deliveries.first(where: { $0.id == message.id }),
          state.message(item, for: identity) == message
        else { throw AssistantMailError.denied }
      }
      return ((), false)
    }
  }

  public func acknowledge(
    for identity: MCPAssistantIdentity, messageID: UUID,
    authorize: @Sendable (AssistantMailRoute) -> Bool = { _ in true }
  ) throws {
    var approved: AssistantMailRoute?
    try update(
      beforeCommit: { try self.authorizeCommit(approved, authorize: authorize) },
      {
        state, _ in
        guard let index = state.deliveries.firstIndex(where: { $0.id == messageID }),
          let route = state.routes.first(where: {
            $0.id == state.deliveries[index].routeID && $0.recipient == identity
          }), state.isAvailable(route), authorize(route), !Task.isCancelled
        else { throw AssistantMailError.denied }
        approved = route
        let changed = state.deliveries[index].text != nil
        state.deliveries[index].text = nil
        return ((), changed)
      })
  }
}
