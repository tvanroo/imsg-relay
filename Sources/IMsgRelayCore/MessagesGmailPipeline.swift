import Foundation
import IMsgCore
import RelayCore

/// Wraps the live `RelayService` (Messages -> Gmail) as an isolated `ManagedPipeline`
/// inside `PipelineSupervisor` so sibling pipelines (Photos, Voice Memos, etc.) can
/// fail or pause without ever interrupting message relaying.
public actor MessagesGmailPipeline: ManagedPipeline {
  public nonisolated let id = "messages_gmail"
  public nonisolated let kind: PipelineKind = .messagesGmail
  public nonisolated let displayName = "Messages -> Gmail"

  private var relayService: RelayService?
  private let serviceFactory: @Sendable () throws -> RelayService
  private let statsProvider: (@Sendable () -> RelayStatsSnapshot?)?
  private var lastState: PipelineState = .idle
  private var lastActivityAt: Date?
  private var lastError: String?

  public init(
    relayService: RelayService? = nil,
    statsProvider: (@Sendable () -> RelayStatsSnapshot?)? = nil,
    serviceFactory: @escaping @Sendable () throws -> RelayService
  ) {
    self.relayService = relayService
    self.statsProvider = statsProvider
    self.serviceFactory = serviceFactory
  }

  public func attachService(_ service: RelayService) {
    self.relayService = service
  }

  public func start() async {
    lastError = nil
    do {
      let service: RelayService
      if let existing = relayService {
        service = existing
      } else {
        service = try serviceFactory()
        self.relayService = service
      }
      await service.start()
      let (running, paused) = await service.runningState()
      lastState = paused ? .paused : (running ? .running : .idle)
      lastActivityAt = Date()
    } catch {
      lastError = error.localizedDescription
      if error.localizedDescription.contains("code: 23")
        || error.localizedDescription.localizedCaseInsensitiveContains("authorization denied")
      {
        lastState = .permissionDenied
      } else {
        lastState = .error
      }
    }
  }

  public func stop() async {
    if let service = relayService {
      await service.stop()
    }
    lastState = .idle
  }

  public func handleSystemSleep() async {
    if let service = relayService {
      await service.flushAllBatches()
    }
  }

  public func handleSystemWake() async {
    if let service = relayService {
      await service.handleSystemWake()
      let (running, paused) = await service.runningState()
      lastState = paused ? .paused : (running ? .running : .idle)
    } else {
      await start()
    }
  }

  public func healthSnapshot() async -> PipelineHealthSnapshot {
    if let service = relayService {
      let (running, paused) = await service.runningState()
      if lastError == nil {
        lastState = paused ? .paused : (running ? .running : .idle)
      }
    }
    let stats = statsProvider?()
    var metrics: [String: String] = [:]
    if let stats {
      metrics["totalRelayedMessages"] = "\(stats.totalRelayedMessages)"
      metrics["trackedThreads"] = "\(stats.trackedThreads)"
      metrics["syncedContacts"] = "\(stats.syncedContacts)"
      metrics["lastRowID"] = "\(stats.lastRowID)"
    }
    return PipelineHealthSnapshot(
      id: id,
      kind: kind,
      displayName: displayName,
      state: lastState,
      lastActivityAt: lastActivityAt ?? stats?.lastRelayedAt,
      lastVerifiedDeliveryAt: stats?.lastRelayedAt,
      pendingCount: 0,
      errorMessage: lastError,
      metrics: metrics
    )
  }
}
