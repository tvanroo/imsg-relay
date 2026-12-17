import IMsgRelayCore
import RelayCore
import Testing

@testable import IMsgRelayApp

struct RouteReviewTests {
  private func choice(
    _ route: CopyRoute, configured: Bool = true, issues: [String] = [], paused: Bool = false
  ) -> RouteChoice {
    RouteChoice(
      id: route, title: "Repeated name", scope: "Same scope", configured: configured,
      blockers: issues, target: EditorTarget(.archiveFlows), google: false, paused: paused)
  }

  private func archive(_ count: Int = 3) -> MultiRelayConfig {
    var config = MultiRelayConfig()
    config.destinations = (1...count).map {
      DestinationConfig(id: String($0), name: "Same", kind: .immich)
    }
    for index in 1...count { config.setRoute(true, from: .photos, to: String(index)) }
    return config
  }

  private func rows(_ config: MultiRelayConfig) -> [RouteChoice] {
    config.destinations.map { storage in
      let route = CopyRoute(from: .photos, to: .storage(storage.id))
      let restrictions = config.routePolicy.blockers(for: route).map { String(describing: $0) }
      let issues = config.archiveIssues(
        for: .photos, storage: storage, backupPaused: false, canReadPhotos: true)
      return choice(
        route, configured: config.routes(.photos, to: storage.id),
        issues: restrictions + issues, paused: config.routePolicy.paused.contains(route))
    }
  }

  @Test func removalShowsImplicitPromotionAmongOneHundredIdenticallyNamedRoutes() {
    let original = archive(100)
    var draft = original
    draft.setRoute(false, from: .photos, to: "1")
    let review = RouteReview(
      before: rows(original), after: rows(draft), original: original, draft: draft,
      endpoint: .photos)
    #expect(review.changes.map(\.id.to) == [.storage("1"), .storage("2")])
    #expect(review.changes.first?.title == "Remove route")
    #expect(review.changes.last?.title == "Make primary archive")
    #expect(review.unchanged.count == 98)
    #expect(review.heading == "Review changes · 2 routes affected")
    let fromStorage = RouteReview(
      before: rows(original), after: rows(draft), original: original, draft: draft,
      endpoint: .storage("1"))
    #expect(fromStorage.changes.map(\.id) == review.changes.map(\.id))
    #expect(fromStorage.unchanged.isEmpty)
  }

  @Test func restoringPrimarySurfacesPreviouslyDormantCopiesAndRetainsManualPause() {
    var original = archive()
    original.photos.liveWatchEnabled = true
    original.removeStorage("1")
    original.destinations.append(DestinationConfig(id: "new", name: "New", kind: .immich))
    let paused = CopyRoute(from: .photos, to: .storage("3"))
    original.routePolicy.paused.insert(paused)
    var draft = original
    draft.setRoute(true, from: .photos, to: "new")
    let review = RouteReview(
      before: rows(original), after: rows(draft), original: original, draft: draft,
      endpoint: .storage("new"))
    #expect(review.changes.count == 3)
    #expect(review.changes.first { $0.id.to == .storage("2") }?.willCatchUp == true)
    let stillPaused = review.changes.first { $0.id == paused }
    #expect(stillPaused?.row.summary == "Paused")
    #expect(stillPaused?.willCatchUp == false)
    #expect(review.changes.first { $0.id.to == .storage("new") }?.willCatchUp == false)
  }

  @Test func changingOnlyConflictPrecedenceIsAnEdit() {
    var original = archive(1)
    original.destinations[0].immichTwoWayFavorites = true
    var draft = original
    draft.routePolicy.preferredLibraries["1"] = .applePhotos
    let incoming = choice(CopyRoute(from: .storage("1"), to: .photos))
    let review = RouteReview(
      before: [incoming], after: [incoming], original: original, draft: draft, endpoint: .photos)
    #expect(review.changes.first?.title == "Change preferred library")
    #expect(review.changes.first?.detail.contains("Apple Photos") == true)
    #expect(review.unchanged.isEmpty)
  }

  @Test func changingContactAccessShowsDependentImportAndNoUnusedRoutes() {
    let original = MultiRelayConfig()
    var draft = original
    draft.routePolicy.readDisabled.insert(.contacts)
    let incoming = CopyRoute(from: .google("primary"), to: .contacts)
    let unused = CopyRoute(from: .contacts, to: .storage("1"))
    let blocked = draft.googleIssues(
      for: incoming, enabled: true, connected: true, settings: RelayConfig())
    let review = RouteReview(
      before: [choice(incoming), choice(unused, configured: false)],
      after: [
        choice(incoming, issues: blocked), choice(unused, configured: false, issues: ["Off"]),
      ],
      original: original, draft: draft, endpoint: .storage("1"))
    #expect(review.changes.map(\.id) == [incoming])
    #expect(review.permissions.count == 1)
    #expect(review.permissions.first?.enabled == false)
  }

  @Test func liftingOneRefusalKeepsOtherEndBlockedEvenWithoutConfiguredCopy() {
    let route = CopyRoute(from: .photos, to: .storage("1"))
    var original = MultiRelayConfig()
    original.routePolicy.destinationRefusals.insert(route)
    original.routePolicy.sourceRefusals.insert(route)
    var draft = original
    draft.routePolicy.sourceRefusals.remove(route)
    let review = RouteReview(
      before: [choice(route, configured: false, issues: ["Source", "Destination"])],
      after: [choice(route, configured: false, issues: ["Destination"])],
      original: original, draft: draft, endpoint: .storage("1"))
    #expect(review.changes.first?.detail.contains("Source allows this destination") == true)
    #expect(review.changes.first?.row.blockers == ["Destination"])
    #expect(review.changes.first?.row.configured == false)
  }

  @Test func revertedPreferenceAndImplicitLibraryPinAloneDoNotAllowSave() {
    var original = archive(1)
    original.assistantLibrary = nil
    var draft = original
    draft.pinAssistantLibrary()
    draft.routePolicy.preferredLibraries["1"] = .immich
    #expect(draft != original)
    let incoming = choice(CopyRoute(from: .storage("1"), to: .photos))
    let review = RouteReview(
      before: [incoming], after: [incoming], original: original, draft: draft, endpoint: .photos)
    #expect(!review.hasChanges)
    #expect(review.unchanged.count == 1)
  }

  @Test func restoringGlobalPermissionWithoutConfiguredCopiesIsStillVisible() {
    var original = MultiRelayConfig()
    original.routePolicy.writeDisabled.insert(.storage("A"))
    let draft = MultiRelayConfig()
    let review = RouteReview(
      before: [], after: [], original: original, draft: draft, endpoint: .storage("A"))
    #expect(review.hasChanges)
    #expect(review.heading == "Review permissions")
    #expect(review.permissions.first?.enabled == true)
    #expect(review.permissions.first?.reading == false)
    #expect(review.permissions.first?.endpoint == .storage("A"))
    #expect(review.changes.isEmpty)
  }

  @Test func multipleRestrictionChangesDoNotDuplicateOrUnpauseARoute() {
    var original = archive(1)
    let route = CopyRoute(from: .photos, to: .storage("1"))
    original.routePolicy.paused.insert(route)
    original.routePolicy.readDisabled.insert(.photos)
    original.routePolicy.writeDisabled.insert(.storage("1"))
    var draft = original
    draft.routePolicy.readDisabled.remove(.photos)
    draft.routePolicy.writeDisabled.remove(.storage("1"))
    let review = RouteReview(
      before: [choice(route, issues: ["Read", "Write", "Pause"], paused: true)],
      after: [choice(route, issues: ["Pause"], paused: true)],
      original: original, draft: draft, endpoint: .photos)
    #expect(review.permissions.count == 2)
    #expect(review.heading == "Review changes · 1 route affected")
    #expect(review.changes.count == 1)
    #expect(review.changes.first?.heading == "Update route · Paused")
    #expect(review.changes.first?.willCatchUp == false)
  }
}
