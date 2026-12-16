import CryptoKit
import Foundation

/// Persist the capability digest only. Include both server-issued IDs, since a client name
/// can identify many independent grants across multiple devices.
public struct MCPAssistantIdentity: Hashable, Codable, Sendable {
  let digest: String
  let isRemote: Bool

  private init(_ key: String, isRemote: Bool) {
    self.digest = MCPTokenCodec.base64URLEncode(Data(SHA256.hash(data: Data(key.utf8))))
    self.isRemote = isRemote
  }

  public static func local(token: String) -> Self {
    Self("local:\(token.lowercased())", isRemote: false)
  }

  public static func remote(deviceID: String, grantID: String) -> Self {
    Self("remote:\(deviceID.utf8.count):\(deviceID):\(grantID)", isRemote: true)
  }
}

public struct MCPResourceSelection: Codable, Equatable, Sendable {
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

  public init() {}

  func require(
    _ checker: any TCCAuthorizationChecking, source: MCPSource,
    selection: MCPResourceSelection? = nil
  ) {
    lock.withLock { checks[source] = Check(checker: checker, source: source, selection: selection) }
  }

  func verify() async throws {
    let pending = lock.withLock { Array(checks.values) }
    for check in pending {
      try Task.checkCancellation()
      let status: TCCAuthorizationStatus
      if let selection = check.selection {
        status = await check.checker.status(for: check.source, selection: selection)
      } else {
        status = await check.checker.status(for: check.source)
      }
      guard status == .authorized else { throw MCPErrorPayload.tccRequired() }
    }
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
