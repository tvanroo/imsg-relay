import Foundation

public enum PipelineKind: String, Codable, Sendable, CaseIterable {
  case messagesGmail = "messages_gmail"
  case photosArchive = "photos_archive"
  case voiceMemos = "voice_memos"
  case appleNotes = "apple_notes"
  case contactsSnapshot = "contacts_snapshot"

  public var displayName: String {
    switch self {
    case .messagesGmail: return "Messages -> Gmail"
    case .photosArchive: return "Apple Photos -> Archive"
    case .voiceMemos: return "Voice Memos -> Archive"
    case .appleNotes: return "Apple Notes -> Archive"
    case .contactsSnapshot: return "Apple Contacts -> Snapshot"
    }
  }
}

public enum PipelineState: String, Codable, Sendable {
  case idle
  case running
  case paused
  case pausedDiskFull = "paused_disk_full"
  case permissionDenied = "permission_denied"
  case destinationOffline = "destination_offline"
  case degraded
  case error

  public var isHealthy: Bool {
    switch self {
    case .idle, .running, .paused:
      return true
    case .pausedDiskFull, .permissionDenied, .destinationOffline, .degraded, .error:
      return false
    }
  }
}

public struct PipelineHealthSnapshot: Codable, Sendable, Equatable, Identifiable {
  public let id: String
  public let kind: PipelineKind
  public let displayName: String
  public let state: PipelineState
  public let lastActivityAt: Date?
  public let lastVerifiedDeliveryAt: Date?
  public let pendingCount: Int
  public let errorMessage: String?
  public let metrics: [String: String]

  public init(
    id: String,
    kind: PipelineKind,
    displayName: String,
    state: PipelineState,
    lastActivityAt: Date? = nil,
    lastVerifiedDeliveryAt: Date? = nil,
    pendingCount: Int = 0,
    errorMessage: String? = nil,
    metrics: [String: String] = [:]
  ) {
    self.id = id
    self.kind = kind
    self.displayName = displayName
    self.state = state
    self.lastActivityAt = lastActivityAt
    self.lastVerifiedDeliveryAt = lastVerifiedDeliveryAt
    self.pendingCount = pendingCount
    self.errorMessage = errorMessage
    self.metrics = metrics
  }
}

public struct PipelineEvent: Codable, Sendable, Identifiable, Equatable {
  public enum Level: String, Codable, Sendable {
    case info
    case relayed
    case skipped
    case warning
    case error
  }

  public let id: UUID
  public let timestamp: Date
  public let pipelineID: String
  public let level: Level
  public let summary: String

  public init(
    id: UUID = UUID(),
    timestamp: Date = Date(),
    pipelineID: String,
    level: Level,
    summary: String
  ) {
    self.id = id
    self.timestamp = timestamp
    self.pipelineID = pipelineID
    self.level = level
    self.summary = summary
  }
}

public protocol ManagedPipeline: Actor {
  var id: String { get }
  var kind: PipelineKind { get }
  var displayName: String { get }

  func start() async
  func stop() async
  func handleSystemSleep() async
  func handleSystemWake() async
  func healthSnapshot() async -> PipelineHealthSnapshot
}
