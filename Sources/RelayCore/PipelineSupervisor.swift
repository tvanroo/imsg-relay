import Foundation

/// Supervises independent source->destination pipelines so failures, hangs,
/// permission denials, or offline destinations in one pipeline never starve
/// or crash sibling pipelines.
public actor PipelineSupervisor {
  private var pipelines: [String: any ManagedPipeline] = [:]
  private var order: [String] = []
  private var startupTasks: [String: Task<Void, Never>] = [:]
  private var lastStartupErrors: [String: String] = [:]
  private let onEvent: (@Sendable (PipelineEvent) -> Void)?

  public init(onEvent: (@Sendable (PipelineEvent) -> Void)? = nil) {
    self.onEvent = onEvent
  }

  public func register(_ pipeline: any ManagedPipeline) async {
    let id = await pipeline.id
    let displayName = await pipeline.displayName
    if pipelines[id] == nil {
      order.append(id)
    }
    pipelines[id] = pipeline
    emit(pipelineID: id, level: .info, summary: "Registered pipeline \(displayName)")
  }

  public func unregister(id: String) async {
    startupTasks[id]?.cancel()
    startupTasks.removeValue(forKey: id)
    if let existing = pipelines.removeValue(forKey: id) {
      await existing.stop()
    }
    order.removeAll { $0 == id }
    lastStartupErrors.removeValue(forKey: id)
  }

  public func registeredIDs() -> [String] {
    order
  }

  /// Launches each registered pipeline in its own isolated Task so slow startup or
  /// errors in one pipeline never block sibling pipelines.
  public func startAll() async {
    for id in order {
      startPipelineIsolated(id: id)
    }
  }

  public func startPipeline(id: String) async {
    startPipelineIsolated(id: id)
    if let task = startupTasks[id] {
      await task.value
    }
  }

  private func startPipelineIsolated(id: String) {
    guard let pipeline = pipelines[id] else { return }
    startupTasks[id]?.cancel()
    lastStartupErrors.removeValue(forKey: id)
    let task = Task(priority: .userInitiated) {
      await pipeline.start()
    }
    startupTasks[id] = task
  }

  public func stopAll() async {
    for id in order {
      startupTasks[id]?.cancel()
    }
    startupTasks.removeAll()
    await withTaskGroup(of: Void.self) { group in
      for id in order {
        if let pipeline = pipelines[id] {
          group.addTask {
            await pipeline.stop()
          }
        }
      }
    }
  }

  public func stopPipeline(id: String) async {
    startupTasks[id]?.cancel()
    startupTasks.removeValue(forKey: id)
    if let pipeline = pipelines[id] {
      await pipeline.stop()
    }
  }

  public func restartPipeline(id: String) async {
    await stopPipeline(id: id)
    await startPipeline(id: id)
  }

  public func handleSystemSleep() async {
    await withTaskGroup(of: Void.self) { group in
      for id in order {
        if let pipeline = pipelines[id] {
          group.addTask {
            await pipeline.handleSystemSleep()
          }
        }
      }
    }
  }

  public func handleSystemWake() async {
    await withTaskGroup(of: Void.self) { group in
      for id in order {
        if let pipeline = pipelines[id] {
          group.addTask {
            await pipeline.handleSystemWake()
          }
        }
      }
    }
  }

  public func healthSnapshots() async -> [PipelineHealthSnapshot] {
    var snapshotsByID: [String: PipelineHealthSnapshot] = [:]
    await withTaskGroup(of: (String, PipelineHealthSnapshot).self) { group in
      for id in order {
        if let pipeline = pipelines[id] {
          group.addTask {
            let snap = await pipeline.healthSnapshot()
            return (id, snap)
          }
        }
      }
      for await (id, snap) in group {
        snapshotsByID[id] = snap
      }
    }
    return order.compactMap { snapshotsByID[$0] }
  }

  public func snapshot(for id: String) async -> PipelineHealthSnapshot? {
    guard let pipeline = pipelines[id] else { return nil }
    return await pipeline.healthSnapshot()
  }

  private func emit(pipelineID: String, level: PipelineEvent.Level, summary: String) {
    onEvent?(PipelineEvent(pipelineID: pipelineID, level: level, summary: summary))
  }
}
