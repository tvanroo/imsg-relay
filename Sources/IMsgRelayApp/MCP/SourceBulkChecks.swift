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
    results = [:]
  }

  /// Process sequentially so the user can stop between stores. Discard a late result
  /// even if the underlying read could not be interrupted or a new batch already began.
  func run(
    _ runID: UUID,
    read: @MainActor (MCPSource) async -> SourceSetupObservation?,
    publish: @MainActor (MCPSource, SourceSetupObservation) -> Void
  ) async {
    guard id == runID else { return }
    defer { if id == runID { id = nil } }
    for source in queue {
      guard !Task.isCancelled, id == runID else { return }
      let observation = await read(source)
      guard !Task.isCancelled, id == runID else { return }
      if let observation {
        results[source] = observation.result
        publish(source, observation)
      } else {
        results[source] = SourceReadiness(
          .unavailable, "Current settings could not be verified. Check this source separately.")
      }
      await Task.yield()
    }
  }
}
