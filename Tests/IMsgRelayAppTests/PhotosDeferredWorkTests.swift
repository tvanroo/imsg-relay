import Foundation
import RelayCore
import Testing

@testable import IMsgRelayApp

struct PhotosDeferredWorkTests {
  private func settings() -> MultiRelayConfig {
    var config = MultiRelayConfig()
    config.destinations = ["first", "second", "new"].map {
      DestinationConfig(id: $0, name: "My storage", kind: .localVolume)
    }
    config.selectPrimary("first", for: .photos)
    config.setArchiveEnabled(true, for: .photos)
    config.photos.liveWatchEnabled = true
    config.setRoute(true, from: .photos, to: "second")
    return config
  }

  @Test func changeAfterSnapshotSurvivesCompletionAndRestartWithoutAddingAnotherDestination() throws
  {
    let name = "PhotosDeferredTests." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    var work = PhotosDeferredWork.load(from: defaults)
    #expect(work.legacy)
    work.begin(["first", "second"])
    for _ in 0..<100 { work.deferLive(["first", "second"]) }
    work.finish(unavailable: ["second"])
    work.save(to: defaults)
    let restored = PhotosDeferredWork.load(from: defaults)
    #expect(restored == work)
    #expect(restored.live == ["first", "second"])
    #expect(restored.offline == ["second"])
    var config = settings()
    config.setRoute(true, from: .photos, to: "new")
    func ready(
      _ config: MultiRelayConfig, authorized: Bool = true, paused: Bool = false,
      busy: Bool = false, limited: Bool = false
    ) -> Set<String> {
      work.eligible(
        config: config, authorized: authorized, paused: paused, busy: busy, limited: limited)
    }
    #expect(ready(config, authorized: false).isEmpty)
    #expect(ready(config, limited: true).isEmpty)
    #expect(ready(config, busy: true).isEmpty)
    #expect(ready(config, paused: true).isEmpty)
    #expect(ready(config) == ["first", "second"])
    config.routePolicy.paused.insert(CopyRoute(from: .photos, to: .storage("second")))
    #expect(ready(config) == ["first"])
    work.begin(["first"])
    work.finish(unavailable: [])
    #expect(ready(config).isEmpty)
    config.routePolicy.paused.removeAll()
    #expect(ready(config) == ["second"])
    work.begin(["second"])
    work.finish(unavailable: [])
    #expect(ready(config).isEmpty)
  }

  @Test func closedAppCatchUpRemembersOnlyPreviouslyBackedUpDestinations() {
    var work = PhotosDeferredWork(legacy: true)
    work.resumeWatch(active: ["first"])
    #expect(work.live == ["first"])
    work.begin(["first", "second"])
    work.finish(unavailable: ["second"])
    work.resumeWatch(active: ["first", "second", "new"])
    #expect(work.live == ["first"])
    #expect(work.offline == ["second"])
    work.begin(["first"])
    work.resumeWatch(active: ["first", "new"])
    #expect(work.live.isEmpty)
    #expect(work.interrupted == ["first"])
    work.finish(unavailable: [])
    var config = settings()
    config.selectPrimary("new", for: .photos)
    config.setRoute(false, from: .photos, to: "first")
    work.prune(using: config)
    work.resumeWatch(active: ["first", "new"])
    #expect(work.live.isEmpty)
    work = PhotosDeferredWork(stopped: true)
    work.resumeWatch(active: ["first"])
    #expect(work.live.isEmpty)
  }

  @Test func legacyLaunchAndKnownEmptyScopeRemainDistinct() {
    var work = PhotosDeferredWork(legacy: true)
    func launch() -> Set<String> {
      work.launchScope(active: ["new"], checkpoint: true, saved: true, pending: true, initial: true)
    }
    #expect(launch() == ["new"])
    work.begin(["second"])
    #expect(launch().isEmpty)
    work.finish(unavailable: ["second"])
    var config = settings()
    config.setRoute(false, from: .photos, to: "second")
    config.setRoute(true, from: .photos, to: "new")
    work.prune(using: config)
    #expect(work.offline.isEmpty)
    #expect(launch().isEmpty)
    work = PhotosDeferredWork(stopped: true)
    #expect(launch().isEmpty)
  }

  @Test func recoveringOneRouteDoesNotEnrollTheNewOneInHistory() {
    var before = settings()
    before.destinations[1].enabled = false
    var after = before
    after.setRoute(true, from: .photos, to: "new")
    after.destinations[1].enabled = true
    #expect(after.photoCatchUpIDs(after: before, manuallyPaused: false) == ["second"])
    #expect(after.photoCatchUpIDs(after: before, manuallyPaused: true).isEmpty)
    after.photos.liveWatchEnabled = false
    #expect(after.photoCatchUpIDs(after: before, manuallyPaused: false).isEmpty)
  }

  @Test func liveOnlyRetryCannotSurviveDisablingWatchAsAnIndependentBackup() {
    var work = PhotosDeferredWork()
    work.liveOffline.insert("first")
    work.offline.insert("second")
    var config = settings()
    config.photos.liveWatchEnabled = false
    #expect(
      work.eligible(config: config, authorized: true, paused: false, busy: false, limited: false)
        == ["second"])
    config.photos.liveWatchEnabled = true
    #expect(
      work.eligible(config: config, authorized: true, paused: false, busy: false, limited: false)
        == ["first", "second"])
  }
}
