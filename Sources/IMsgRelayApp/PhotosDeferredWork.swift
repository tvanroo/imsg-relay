import Foundation
import PhotosRelayCore
import RelayCore

/// Deferred work is scoped to the destinations selected when the event arrived.
/// Store only route IDs. Never put library contents or PhotoKit IDs in defaults.
struct PhotosDeferredWork: Codable, Equatable {
  var live = Set<String>()
  var offline = Set<String>()
  var interrupted = Set<String>()
  var watchedBaseline = Set<String>()
  var liveOffline = Set<String>()
  var stopped = false
  var legacy = false

  var unavailable: Set<String> { offline.union(liveOffline) }

  static let key = "photosDeferredWork.v1"

  static func load(from defaults: UserDefaults = .standard) -> Self {
    guard let data = defaults.data(forKey: key) else { return Self(legacy: true) }
    return (try? JSONDecoder().decode(Self.self, from: data)) ?? Self(stopped: true)
  }

  func save(to defaults: UserDefaults = .standard) {
    if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
  }

  mutating func deferLive(_ ids: Set<String>) {
    guard !ids.isEmpty else { return }
    legacy = false
    live.formUnion(ids)
  }

  mutating func begin(_ ids: Set<String>) {
    legacy = false
    stopped = false
    interrupted = ids
    live.subtract(ids)
    offline.subtract(ids)
    liveOffline.subtract(ids)
  }

  mutating func finish(unavailable: Set<String>) {
    watchedBaseline.formUnion(interrupted.subtracting(unavailable))
    offline.formUnion(unavailable.intersection(interrupted))
    interrupted.removeAll()
  }

  mutating func prune(using config: MultiRelayConfig) {
    let selected = Set(config.destinations.map(\.id).filter { config.routes(.photos, to: $0) })
    live.formIntersection(selected)
    offline.formIntersection(selected)
    liveOffline.formIntersection(selected)
    interrupted.formIntersection(selected)
    watchedBaseline.formIntersection(selected)
  }

  /// Reconcile changes made while the app was closed. A newly selected drive
  /// never inherits another drive's baseline on the next launch.
  mutating func resumeWatch(active: Set<String>) {
    guard !stopped else { return }
    let previous = legacy ? active : watchedBaseline.intersection(active)
    deferLive(previous.subtracting(interrupted))
  }

  func eligible(
    config: MultiRelayConfig, authorized: Bool, paused: Bool, busy: Bool, limited: Bool
  ) -> Set<String> {
    guard authorized, !paused, !busy, !limited else { return [] }
    let active = Set(config.activeDestinations(for: .photos).map(\.id))
    let wanted = config.photos.liveWatchEnabled ? live.union(unavailable) : offline
    return active.intersection(wanted)
  }

  func launchScope(
    active: Set<String>, checkpoint: Bool, saved: Bool, pending: Bool, initial: Bool
  ) -> Set<String> {
    guard !stopped else { return [] }
    if !interrupted.isEmpty { return active.intersection(interrupted) }
    guard legacy, live.isEmpty, unavailable.isEmpty else { return [] }
    // Existing installations may have an older checkpoint without route IDs.
    return checkpoint || saved || pending || initial ? active : []
  }
}

extension RelayViewModel {
  var photoRouteIDs: Set<String> {
    Set(multiConfig.activeDestinations(for: .photos).map(\.id))
  }

  func deferWatchedPhotos() {
    guard multiConfigReadable, multiConfig.photos.liveWatchEnabled, !photosBackupPaused else {
      return
    }
    photosDeferred.deferLive(photoRouteIDs)
  }

  var waitingPhotoStorage: Set<String> {
    let waiting =
      multiConfig.photos.liveWatchEnabled ? photosDeferred.unavailable : photosDeferred.offline
    return waiting.intersection(photoRouteIDs)
  }

  func resumeDeferredPhotosIfNeeded() async {
    guard !checkingDeferredPhotos, healthMonitorTask != nil, !Task.isCancelled,
      multiConfigReadable, photosThrottleWait.reason == nil,
      !photosDeferred.live.isEmpty || !photosDeferred.unavailable.isEmpty
    else { return }
    checkingDeferredPhotos = true
    defer { checkingDeferredPhotos = false }
    func eligible() -> Set<String> {
      photosDeferred.eligible(
        config: multiConfig, authorized: photosAuthorization.canReadAssets,
        paused: photosBackupPaused, busy: isRunningPhotosTask || livePhotoTransfers > 0,
        limited: SystemPowerMonitor.activePauseState(for: multiConfig.throttle) != nil)
    }
    let requested = eligible()
    guard !requested.isEmpty else { return }
    let settings = multiConfig
    let revision = photosDeferred
    var ready = requested.subtracting(revision.unavailable)
    for target in settings.activeDestinations(for: .photos)
    where requested.contains(target.id) && revision.unavailable.contains(target.id) {
      guard !Task.isCancelled, healthMonitorTask != nil, revision == photosDeferred,
        settings == multiConfig, eligible().contains(target.id)
      else { return }
      if let destination = try? makeDestination(from: target),
        let health = try? await destination.checkHealth(), health.isReachable && health.isWritable
      {
        ready.insert(target.id)
      }
    }
    // Authority can change while checking a drive. Never use the pre-await decision.
    guard !Task.isCancelled, healthMonitorTask != nil, multiConfigReadable,
      settings == multiConfig, revision == photosDeferred, !ready.isEmpty,
      ready.isSubset(of: eligible())
    else { return }
    runPhotosBackfill(start: .automatic, only: ready)
  }
}
