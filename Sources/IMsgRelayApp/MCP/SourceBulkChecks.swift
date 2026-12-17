import Foundation
import PhotosRelayCore
import RelayReadModel
import SwiftUI

/// A single-source probe only observes existing access. Permission requests are separate UI actions.
struct SourceSetupObservation: Sendable {
  let status: TCCAuthorizationStatus
  let result: SourceReadiness
  let photos: PhotosAuthorizationState?

  static func read(_ probe: SourceReadinessProbe) async -> Self {
    let (status, result) = await probe.check()
    var photos: PhotosAuthorizationState?
    if probe.source == .photos, !Task.isCancelled {
      photos = await LivePhotosLibraryProvider(
        metadataEnricher: LivePhotosSQLiteEnricher(databasePath: probe.photosPath)
      ).authorizationStatus()
    }
    return Self(status: status, result: result, photos: photos)
  }

  @MainActor
  func publish(for source: MCPSource, to mcpVM: RelayMCPViewModel, relayVM: RelayViewModel?) {
    mcpVM.tccStatuses[source] = status
    mcpVM.sourceReadiness[source] = result
    if source == .contacts {
      mcpVM.contactsAuthorized = status == .authorized
      relayVM?.contactsAuthorized = mcpVM.contactsAuthorized
    } else if let photos {
      relayVM?.photosAuthorization = photos
      mcpVM.photosAuthorization = photos
    }
    mcpVM.refreshKeepAwakeConditions()
  }
}

@MainActor
final class SourceBulkChecks: ObservableObject {
  @Published private(set) var id: UUID?
  @Published private(set) var queue: [MCPSource] = []
  @Published private(set) var results: [MCPSource: SourceReadiness] = [:]
  @Published private(set) var cancelled = false

  private var skipped = Set<MCPSource>()

  var active: MCPSource? {
    guard id != nil, results.count < queue.count else { return nil }
    return queue[results.count]
  }

  static func localSources(_ requested: Set<MCPSource>) -> [MCPSource] {
    // Contact the configured server only when the user includes it.
    SourceGroup.allCases.flatMap(\.sources).filter { requested.contains($0) && $0 != .immich }
  }

  func start(_ sources: Set<MCPSource>, includeImmich: Bool = false) {
    queue = Self.localSources(sources)
    if includeImmich && sources.contains(.immich) { queue.append(.immich) }
    skipped.removeAll()
    results = [:]
    cancelled = false
    id = queue.isEmpty ? nil : UUID()
  }

  func cancel() {
    guard id != nil else { return }
    cancelled = true
    id = nil
  }

  func reset() {
    cancel()
    cancelled = false
    queue = []
    skipped.removeAll()
    results = [:]
  }

  /// Process sequentially so the user can stop between stores. Discard a late result
  /// even if the underlying read could not be interrupted or a new batch already began.
  func run(
    _ runID: UUID,
    context: (@MainActor (MCPSource) -> SourceCheckContext)? = nil,
    read: @MainActor (MCPSource) async -> SourceSetupObservation?,
    publish: @MainActor (MCPSource, SourceSetupObservation) -> Void
  ) async {
    guard id == runID else { return }
    defer { if id == runID { id = nil } }
    for source in queue {
      guard !Task.isCancelled, id == runID else { return }
      let before = context?(source)
      let observation = await read(source)
      guard !Task.isCancelled, id == runID else { return }
      if let before, let current = context?(source), current != before {
        // A concurrent check owns the current result. Preserve its timestamp and never
        // publish the older probe over it. A removal without a replacement needs a recheck.
        if let replacement = current.result, replacement != before.result {
          results[source] = replacement
        } else {
          results[source] = SourceReadiness(.configure, "Access changed. Check again.")
        }
      } else if let observation {
        results[source] = observation.result
        publish(source, observation)
      } else {
        skipped.insert(source)
        results[source] = SourceReadiness(
          .unavailable, "Current settings could not be verified. Check this source separately.")
      }
      await Task.yield()
    }
  }
}

/// Ignore an in-flight check if another check, permission refresh or folder edit superseded it.
struct SourceCheckContext: Equatable {
  let result: SourceReadiness?
  let status: TCCAuthorizationStatus?
  let bookmarks: [String: Data]
}

extension SourceCheckContext {
  @MainActor
  init(_ source: MCPSource, in model: RelayMCPViewModel) {
    result = model.sourceReadiness[source]
    status = model.tccStatuses[source]
    bookmarks = source == .folders ? model.policy.folderBookmarks : [:]
  }
}

extension SourceBulkChecks {
  /// The queue tracks progress. The shared model holds the latest observation for each source.
  func currentResults(
    readiness: [MCPSource: SourceReadiness], statuses: [MCPSource: TCCAuthorizationStatus]
  ) -> [MCPSource: SourceReadiness] {
    var current: [MCPSource: SourceReadiness] = [:]
    for (source, batch) in results {
      guard let latest = readiness[source], latest.checkedAt >= batch.checkedAt else {
        // A skipped probe records its failure only in the batch, never in the shared model.
        if skipped.contains(source) { current[source] = batch }
        continue
      }
      switch latest.state {
      case .ready, .reachable, .limited, .empty:
        guard statuses[source] == .authorized else { continue }
      default: break
      }
      current[source] = latest
    }
    return current
  }
}

/// Keep the original order while individual checks replace stale batch observations.
struct BulkSetupReview {
  let checked: Int
  let needsReview: [MCPSource]
  let unavailable: [MCPSource]

  init(queue: [MCPSource], completed: Set<MCPSource>, current: [MCPSource: SourceReadiness]) {
    let observed = queue.filter { completed.contains($0) }
    checked = observed.count { current[$0] != nil }
    unavailable = observed.filter {
      current[$0]?.state == .unsupported && !LiveScopedReaders.isSupportedInBuild($0)
    }
    needsReview = observed.filter {
      switch current[$0]?.state {
      case .ready, .reachable: false
      case .unsupported: LiveScopedReaders.isSupportedInBuild($0)
      case .empty, .limited, .permission, .restricted, .missing, .configure, .unavailable, .busy,
        nil:
        true
      }
    }
  }

  var summary: String {
    var items = [String]()
    if !needsReview.isEmpty { items.append("\(needsReview.count) to review") }
    if !unavailable.isEmpty { items.append("\(unavailable.count) unsupported") }
    return items.joined(separator: " · ")
  }
}
