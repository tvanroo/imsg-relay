import CryptoKit
import Foundation

/// Persist the capability digest only. Include both server-issued IDs, since a client name
/// can identify many independent grants across multiple devices.
public struct MCPAssistantIdentity: Hashable, Codable, Sendable {
  package let digest: String
  package let isRemote: Bool

  private init(_ key: String, isRemote: Bool) {
    self.digest = MCPTokenCodec.base64URLEncode(Data(SHA256.hash(data: Data(key.utf8))))
    self.isRemote = isRemote
  }

  /// A receive-only destination owned by the Mac. No launcher or cloud grant
  /// can derive this identity through the local: or remote: namespaces.
  package static let draftInbox = Self("mac-relay:draft-inbox:v1", isRemote: false)

  public static func local(token: String) -> Self {
    Self("local:\(token.lowercased())", isRemote: false)
  }

  public static func remote(deviceID: String, grantID: String) -> Self {
    Self("remote:\(deviceID.utf8.count):\(deviceID):\(grantID)", isRemote: true)
  }
}

extension MCPCallerKind {
  /// Pairing and messaging need an authenticated, individual connection. Shared
  /// local sessions and the original cloud catalog cannot participate.
  package var individualAssistantIdentity: MCPAssistantIdentity? {
    guard catalogRevision == .expanded, !isRemote || grantRevision > 0 else { return nil }
    return identity
  }
}

extension MCPPolicySnapshot {
  package func allowsMailEndpoint(_ endpoint: MCPAssistantIdentity) -> Bool {
    endpoint == .draftInbox || endpoint.isRemote
      || (usesIndividualLocalAccess && localAssistants.values.contains(endpoint))
  }
}

public struct MCPResourceSelection: Codable, Equatable, Sendable {
  /// Per source and assistant. The local catalog can have more entries than a single read can use.
  public static let maximumSelectedResources = 250

  public static func limit(for source: MCPSource) -> Int? {
    switch source {
    case .books, .mail, .podcasts, .whatsapp: maximumSelectedResources
    default: nil
    }
  }

  public func exceedsLimit(for source: MCPSource) -> Bool {
    guard let limit = Self.limit(for: source) else { return false }
    return resourceIDs.count > limit
  }

  public func canToggleResource(_ id: String, for source: MCPSource) -> Bool {
    guard let limit = Self.limit(for: source) else { return true }
    return resourceIDs.count < limit || resourceIDs.contains(id)
  }

  public var resourceIDs: Set<String>
  public var fields: Set<String>
  public var bookmarks: [String: Data]
  public var canReadContent: Bool

  public init(
    resourceIDs: Set<String>, fields: Set<String> = [],
    bookmarks: [String: Data] = [:], canReadContent: Bool = false
  ) {
    self.resourceIDs = resourceIDs
    self.fields = fields
    self.bookmarks = bookmarks
    self.canReadContent = canReadContent
  }
}

/// Captures only the permissions actually used by this call. The server and tunnel
/// share the same request-local checks until their last serialization boundary.
public final class MCPAuthorizationChecks: @unchecked Sendable {
  private struct Check: Sendable {
    let checker: any TCCAuthorizationChecking
    let source: MCPSource
    let selection: MCPResourceSelection?
  }

  private let lock = NSLock()
  private var checks: [MCPSource: Check] = [:]
  // Keep the input versions for this reply only. A source can move an item out of
  // scope while a finished reply waits for authorization, encryption or stdout.
  private var inputs: [@Sendable () async throws -> Void] = []

  public init() {}

  func require(
    _ checker: any TCCAuthorizationChecking, source: MCPSource,
    selection: MCPResourceSelection? = nil
  ) {
    lock.withLock { checks[source] = Check(checker: checker, source: source, selection: selection) }
  }

  func requireSnapshot(_ urls: [URL], matching version: String) {
    requireInput {
      guard try ReaderPrivacy.snapshot(urls) == version else { throw ReaderError.busy }
    }
  }

  package func requireInput(_ validate: @escaping @Sendable () async throws -> Void) {
    lock.withLock { inputs.append(validate) }
  }

  func verifyInputs() async throws {
    let pending = lock.withLock { inputs }
    for validate in pending {
      try Task.checkCancellation()
      do {
        try await validate()
      } catch {
        try Task.checkCancellation()
        // Ordinary library changes invalidate a read without requiring a new grant.
        throw MCPErrorPayload.serviceUnavailable()
      }
    }
  }

  func verify() async throws {
    let pending = lock.withLock { Array(checks.values) }
    for check in pending {
      try Task.checkCancellation()
      if let selection = check.selection {
        try await check.checker.requireAccess(for: check.source, selection: selection)
      } else if await check.checker.status(for: check.source) != .authorized {
        throw MCPErrorPayload.tccRequired()
      }
    }
    try await verifyInputs()
  }
}

public enum MCPReadBudget {
  @TaskLocal public static var checks: MCPAuthorizationChecks?
  @TaskLocal public static var deadline: ContinuousClock.Instant?

  static var cutoff: ContinuousClock.Instant {
    let ceiling = ContinuousClock.now.advanced(by: .milliseconds(900))
    return min(deadline ?? ceiling, ceiling)
  }
}

public struct MCPScopedReadRequest: Sendable {
  public let source: MCPSource
  public let selection: MCPResourceSelection
  public let contactsAllowed: Bool
  public let query: String?
  public let cursor: String?
  public let snapshot: String?
  public let limit: Int
  public let deadline: ContinuousClock.Instant

  public init(
    source: MCPSource, selection: MCPResourceSelection, contactsAllowed: Bool = false,
    query: String? = nil, cursor: String? = nil, snapshot: String? = nil,
    limit: Int = 10, deadline: ContinuousClock.Instant = .now.advanced(by: .milliseconds(900))
  ) {
    self.source = source
    self.selection = selection
    self.contactsAllowed = contactsAllowed
    self.query = query
    self.cursor = cursor
    self.snapshot = snapshot
    self.limit = min(25, max(1, limit))
    self.deadline = deadline
  }

  public func checkDeadline() throws {
    try Task.checkCancellation()
    guard ContinuousClock.now < deadline else { throw MCPErrorPayload.serviceUnavailable() }
  }
}

public struct MCPScopedPage: Sendable, Equatable {
  public let records: [NormalizedSourceRecord]
  public let nextCursor: String?
  public let snapshot: String

  public init(records: [NormalizedSourceRecord], nextCursor: String?, snapshot: String) {
    self.records = records
    self.nextCursor = nextCursor
    self.snapshot = snapshot
  }
}

/// Implementations must scope and sanitize before matching. Cursors and raw record keys
/// are private reader state and must never be forwarded to the assistant.
public protocol MCPScopedSourceReading: Sendable {
  func page(_ request: MCPScopedReadRequest) async throws -> MCPScopedPage
  func read(rawRecordKey: String, request: MCPScopedReadRequest) async throws
    -> NormalizedSourceRecord?
  func status() async -> TCCAuthorizationStatus
  func status(for selection: MCPResourceSelection) async -> TCCAuthorizationStatus
  func resources() async throws -> [MCPReaderResource]
}

extension MCPScopedSourceReading {
  public func status(for selection: MCPResourceSelection) async -> TCCAuthorizationStatus {
    await status()
  }
  public func resources() async throws -> [MCPReaderResource] { [] }
}
