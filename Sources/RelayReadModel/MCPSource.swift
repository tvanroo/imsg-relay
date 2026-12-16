import Foundation

public enum MCPSource: String, Codable, CaseIterable, Hashable, Sendable {
  case messages
  case photos
  case notes
  case voiceMemos = "voice_memos"
  case contacts
  case immich
  case safari
  case callHistory = "call_history"
  case whatsapp
  case mail
  case podcasts
  case books
  case folders

  public var isExpanded: Bool {
    switch self {
    case .messages, .photos, .notes, .voiceMemos, .contacts, .immich: return false
    case .safari, .callHistory, .whatsapp, .mail, .podcasts, .books, .folders: return true
    }
  }
}

public enum MCPCatalogRevision: Int, Codable, Sendable {
  case legacy = 1
  case expanded = 2

  public var sources: [MCPSource] {
    MCPSource.allCases.filter { self == .expanded || !$0.isExpanded }
  }
}

public enum MCPCallerKind: Hashable, Sendable {
  case local
  case localAssistant(id: String, catalogRevision: MCPCatalogRevision)
  case remote(
    grantID: String, approvedSources: Set<MCPSource>, previewAllowed: Bool,
    deviceID: String = "", contentSources: Set<MCPSource> = [],
    catalogRevision: MCPCatalogRevision = .legacy, grantRevision: Int = 0
  )

  public var catalogRevision: MCPCatalogRevision {
    switch self {
    case .local: return .legacy
    case .localAssistant(_, let revision), .remote(_, _, _, _, _, let revision, _): return revision
    }
  }

  public var grantRevision: Int {
    if case .remote(_, _, _, _, _, _, let revision) = self { return revision }
    return 0
  }

  public var isRemote: Bool {
    if case .remote = self { return true }
    return false
  }

  public var fingerprint: String {
    switch self {
    case .local: return "local"
    case .remote(let grant, _, _, _, _, .legacy, _): return "remote:\(grant)"
    case .localAssistant:
      return "\(identity?.digest ?? "invalid"):\(catalogRevision.rawValue)"
    case .remote(_, let sources, _, _, let content, .expanded, _):
      let allowed = sources.map(\.rawValue).sorted().joined(separator: ",")
      let readable = content.map(\.rawValue).sorted().joined(separator: ",")
      return "\(identity?.digest ?? "invalid"):2:\(grantRevision):\(allowed):\(readable)"
    }
  }

  var identity: MCPAssistantIdentity? {
    switch self {
    case .local: return nil
    case .localAssistant(let token, _):
      guard UUID(uuidString: token) != nil else { return nil }
      return .local(token: token)
    case .remote(let grant, _, _, let device, _, _, _):
      guard !device.isEmpty, !grant.isEmpty else { return nil }
      return .remote(deviceID: device, grantID: grant)
    }
  }

  public func allows(source: MCPSource) -> Bool {
    if source.isExpanded && (catalogRevision != .expanded || identity == nil) { return false }
    if case .remote(_, let approved, _, _, let content, _, let revision) = self {
      if source.isExpanded {
        guard revision > 0, content.isSubset(of: approved), content.allSatisfy(\.isExpanded)
        else { return false }
      }
      return approved.contains(source)
    }
    return true
  }

  public func allowsContent(source: MCPSource) -> Bool {
    guard allows(source: source) else { return false }
    if case .remote(_, _, _, _, let content, _, _) = self {
      return !source.isExpanded || content.contains(source)
    }
    return true
  }

  public var allowsPreview: Bool {
    if case .remote(_, _, let preview, _, _, _, _) = self { return preview }
    return true
  }
}

public enum MCPErrorCode: String, Codable, Equatable, Sendable {
  case macOffline = "MAC_OFFLINE"
  case sourceDenied = "SOURCE_DENIED"
  case consentChanged = "CONSENT_CHANGED"
  case tccRequired = "TCC_REQUIRED"
  case itemUnavailable = "ITEM_UNAVAILABLE"
  case cursorInvalid = "CURSOR_INVALID"
  case previewBlocked = "PREVIEW_BLOCKED"
  case rateLimited = "RATE_LIMITED"
  case serviceUnavailable = "SERVICE_UNAVAILABLE"
  case resultTooLarge = "RESULT_TOO_LARGE"
}

public enum MCPErrorHint: String, Codable, Equatable, Sendable {
  case wakeMac = "wake_mac"
  case searchGmail = "search_gmail"
  case openPermissions = "open_permissions"
  case reconnect
  case retry
  case none
}

public struct MCPErrorPayload: Error, Codable, Equatable, Sendable {
  public let code: MCPErrorCode
  public let retryable: Bool
  public let retryAfterSeconds: Int?
  public let hint: MCPErrorHint

  public init(
    code: MCPErrorCode,
    retryable: Bool,
    retryAfterSeconds: Int? = nil,
    hint: MCPErrorHint
  ) {
    self.code = code
    self.retryable = retryable
    if let retryAfterSeconds {
      self.retryAfterSeconds = min(max(1, retryAfterSeconds), 3600)
    } else {
      self.retryAfterSeconds = nil
    }
    self.hint = hint
  }

  private enum CodingKeys: String, CodingKey {
    case code
    case retryable
    case retryAfterSeconds
    case hint
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(code, forKey: .code)
    try container.encode(retryable, forKey: .retryable)
    try container.encode(retryAfterSeconds, forKey: .retryAfterSeconds)
    try container.encode(hint, forKey: .hint)
  }

  public static func sourceDenied() -> MCPErrorPayload {
    MCPErrorPayload(code: .sourceDenied, retryable: false, retryAfterSeconds: nil, hint: .none)
  }

  public static func consentChanged() -> MCPErrorPayload {
    MCPErrorPayload(
      code: .consentChanged, retryable: true, retryAfterSeconds: nil, hint: .reconnect)
  }

  public static func tccRequired() -> MCPErrorPayload {
    MCPErrorPayload(
      code: .tccRequired, retryable: false, retryAfterSeconds: nil, hint: .openPermissions)
  }

  public static func itemUnavailable() -> MCPErrorPayload {
    MCPErrorPayload(code: .itemUnavailable, retryable: false, retryAfterSeconds: nil, hint: .none)
  }

  public static func cursorInvalid() -> MCPErrorPayload {
    MCPErrorPayload(code: .cursorInvalid, retryable: false, retryAfterSeconds: nil, hint: .none)
  }

  public static func previewBlocked() -> MCPErrorPayload {
    MCPErrorPayload(code: .previewBlocked, retryable: false, retryAfterSeconds: nil, hint: .none)
  }

  public static func rateLimited(retryAfterSeconds: Int = 5) -> MCPErrorPayload {
    MCPErrorPayload(
      code: .rateLimited, retryable: true, retryAfterSeconds: retryAfterSeconds, hint: .retry)
  }

  public static func serviceUnavailable(retryAfterSeconds: Int = 10) -> MCPErrorPayload {
    MCPErrorPayload(
      code: .serviceUnavailable, retryable: true, retryAfterSeconds: retryAfterSeconds, hint: .retry
    )
  }

  public static func resultTooLarge() -> MCPErrorPayload {
    MCPErrorPayload(code: .resultTooLarge, retryable: false, retryAfterSeconds: nil, hint: .none)
  }
}

public struct TruncationResult: Equatable, Sendable {
  public let text: String
  public let truncated: Bool

  public init(text: String, truncated: Bool) {
    self.text = text
    self.truncated = truncated
  }
}

/// Truncates a string on extended grapheme cluster boundaries without splitting
/// combining characters, emoji sequences, or multi-byte UTF-8 sequences.
public func truncateUTF8OrChars(
  _ value: String,
  maxCharacters: Int,
  maxUTF8Bytes: Int? = nil
) -> TruncationResult {
  if maxCharacters <= 0 || (maxUTF8Bytes.map { $0 <= 0 } ?? false) {
    return TruncationResult(text: "", truncated: !value.isEmpty)
  }
  if value.count <= maxCharacters && (maxUTF8Bytes.map { value.utf8.count <= $0 } ?? true) {
    return TruncationResult(text: value, truncated: false)
  }

  var out = ""
  out.reserveCapacity(min(value.utf8.count, maxUTF8Bytes ?? value.utf8.count))
  var charCount = 0
  var byteCount = 0
  var truncated = false

  for ch in value {
    let chBytes = ch.utf8.count
    if charCount + 1 > maxCharacters {
      truncated = true
      break
    }
    if let maxUTF8Bytes, byteCount + chBytes > maxUTF8Bytes {
      truncated = true
      break
    }
    out.append(ch)
    charCount += 1
    byteCount += chBytes
  }

  return TruncationResult(text: out, truncated: truncated)
}

public enum MCPDateFormatting {
  public static func iso8601UTC(_ date: Date) -> String {
    Date.ISO8601FormatStyle(includingFractionalSeconds: false, timeZone: .gmt).format(date)
  }

  public static func parseISO8601(_ value: String) -> Date? {
    if let parsed = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .gmt)
      .parse(value)
    {
      return parsed
    }
    return try? Date.ISO8601FormatStyle(includingFractionalSeconds: false, timeZone: .gmt).parse(
      value)
  }
}

public struct MCPApprovedSourceEntry: Codable, Equatable, Sendable {
  public let source: MCPSource
  public let canPreview: Bool

  public let canReadContent: Bool?

  public init(source: MCPSource, canPreview: Bool, canReadContent: Bool? = nil) {
    self.source = source
    self.canPreview = !source.isExpanded && canPreview
    self.canReadContent = source.isExpanded ? canReadContent ?? false : nil
  }
}

public struct MCPSourcesListResponse: Codable, Equatable, Sendable {
  public let sources: [MCPApprovedSourceEntry]

  public init(sources: [MCPApprovedSourceEntry]) {
    self.sources = sources
  }
}

public struct MCPSummaryItem: Codable, Equatable, Sendable {
  public let source: MCPSource
  public let id: String
  public let when: String?
  public let title: String
  public let snippet: String
  public let hasPreview: Bool

  public init(
    source: MCPSource,
    id: String,
    when: String?,
    title: String,
    snippet: String,
    hasPreview: Bool
  ) {
    self.source = source
    self.id = id
    self.when = when
    self.title = truncateUTF8OrChars(title, maxCharacters: 160).text
    self.snippet = truncateUTF8OrChars(snippet, maxCharacters: 320).text
    self.hasPreview = hasPreview
  }

  private enum CodingKeys: String, CodingKey {
    case source
    case id
    case when
    case title
    case snippet
    case hasPreview
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(source, forKey: .source)
    try container.encode(id, forKey: .id)
    try container.encode(when, forKey: .when)
    try container.encode(title, forKey: .title)
    try container.encode(snippet, forKey: .snippet)
    try container.encode(hasPreview, forKey: .hasPreview)
  }
}

public struct MCPItemsPage: Codable, Equatable, Sendable {
  public let items: [MCPSummaryItem]
  public let nextCursor: String?

  public init(items: [MCPSummaryItem], nextCursor: String?) {
    self.items = items
    self.nextCursor = nextCursor
  }

  private enum CodingKeys: String, CodingKey {
    case items
    case nextCursor
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(items, forKey: .items)
    try container.encode(nextCursor, forKey: .nextCursor)
  }
}

extension MCPCallerKind: CustomStringConvertible, CustomDebugStringConvertible {
  public var description: String { isRemote ? "remote" : "local" }
  public var debugDescription: String { description }
}
