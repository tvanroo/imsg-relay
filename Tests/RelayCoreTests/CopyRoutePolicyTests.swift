import Foundation
import PhotosRelayCore
import RelayCore
import Testing

@Suite("Saved copy permissions")
struct CopyRoutePolicyTests {
  private func connections(_ count: Int = 100) -> MultiRelayConfig {
    MultiRelayConfig(
      destinations: (0..<count).map {
        DestinationConfig(id: String($0), name: "Archive \($0)", kind: $0 == 0 ? .immich : .smbNAS)
      })
  }

  @Test("Two independent refusals survive removal and restart, even beneath global restrictions")
  func restrictions() throws {
    var config = connections()
    let route = CopyRoute(from: .photos, to: .storage("0"))
    config.setRoute(true, from: .photos, to: "0")
    config.routePolicy.readDisabled.insert(route.from)
    config.routePolicy.writeDisabled.insert(route.to)
    config.routePolicy.sourceRefusals.insert(route)
    config.routePolicy.destinationRefusals.insert(route)
    config.routePolicy.paused.insert(route)
    #expect(config.routePolicy.blockers(for: route).count == 5)
    #expect(config.activeDestinations(for: .photos).isEmpty)
    config.setRoute(false, from: .photos, to: "0")
    config = try JSONDecoder().decode(MultiRelayConfig.self, from: JSONEncoder().encode(config))
    config.setRoute(true, from: .photos, to: "0")
    config.routePolicy.readDisabled.remove(route.from)
    config.routePolicy.writeDisabled.remove(route.to)
    #expect(
      config.routePolicy.blockers(for: route) == [.sourceRefusal, .destinationRefusal, .paused])
    config.routePolicy.sourceRefusals.remove(route)
    config.routePolicy.destinationRefusals.remove(route)
    #expect(config.activeDestinations(for: .photos).isEmpty)
    config.routePolicy.paused.remove(route)
    #expect(config.activeDestinations(for: .photos).map(\.id) == ["0"])
  }

  @Test("100 connections, independent direction, multi-select, search, block and removal")
  func manyConnections() throws {
    var original = connections()
    var draft = original
    for id in ["0", "71", "89"] { draft.setRoute(true, from: .photos, to: id) }
    draft.setRoute(true, from: .notes, to: "89")
    draft.setRoute(true, from: .notes, to: "0")
    draft.setRoute(true, from: .notes, to: "71")
    draft.destinations[0].immichTwoWayImportNewAssets = true
    draft.routePolicy.destinationRefusals.insert(CopyRoute(from: .photos, to: .storage("0")))
    let merged = original.mergeArchiveRoutes(from: draft)
    #expect(merged)
    #expect(original.activeDestinations(for: .photos).map(\.id) == ["71", "89"])
    #expect(original.activeDestinations(for: .notes).map(\.id) == ["89", "71"])
    #expect(original.activeImport(from: "0") != nil)
    #expect(
      original.destinations.filter { $0.name.localizedCaseInsensitiveContains("archive 89") }.map(
        \.id) == ["89"])
    original.setRoute(false, from: .photos, to: "71")
    original.setRoute(false, from: .photos, to: "0")
    #expect(original.activeDestinations(for: .photos).map(\.id) == ["89"])
    #expect(original.activeDestinations(for: .notes).map(\.id) == ["89", "71"])
    #expect(original.activeImport(from: "0") != nil)
    #expect(original.destinations.count == 100)
    original.routePolicy.writeDisabled.insert(.photos)
    #expect(original.activeImport(from: "0") == nil)
    #expect(original.activeDestinations(for: .photos).map(\.id) == ["89"])
  }

  @Test("Policy does not enable helpers, mix account identities, or enable unsupported directions")
  func policies() {
    var policy = CopyRoutePolicy()
    policy.sourceRefusals.insert(CopyRoute(from: .messages, to: .google("one")))
    #expect(!policy.permits(from: .messages, to: .google("one")))
    #expect(policy.permits(from: .voicemail, to: .google("one")))
    #expect(policy.permits(from: .messages, to: .google("two")))
    #expect(!policy.permits(from: .google("one"), to: .messages))
    #expect(!policy.permits(from: .photos, to: .google("two")))
    #expect(!policy.permits(from: .storage("one"), to: .storage("one")))
    #expect(!policy.permits(from: .google("two"), to: .contacts))
  }
}

extension CopyRoutePolicyTests {
  @Test("A single edit wins, conflicts use preference, missing fields cannot propagate deletion")
  func edits() throws {
    let baseline = ArchiveManifest(
      assetID: "local", revisionName: "r1", revisionNumber: 1, revisionFingerprint: "abc",
      effectiveCreationDate: Date(timeIntervalSince1970: 100), mediaType: "image", caption: nil,
      albumNames: [], latitude: 50, longitude: -2, isFavorite: false, components: [])
    let json = #"{"id":"remote","isFavorite":true,"fileCreatedAt":"1970-01-01T00:05:00Z"}"#
    let remote = try JSONDecoder().decode(ImmichRemoteAsset.self, from: Data(json.utf8))
    for preferred in [PreferredLibrary.applePhotos, .immich] {
      let edit = LibraryEdits(
        baseline: baseline, localFavorite: false,
        localDate: Date(timeIntervalSince1970: 200), latitude: 51, longitude: -2,
        remote: remote, preferred: preferred)
      #expect(edit.favorite == .immich)
      #expect(edit.date == preferred)
      #expect(edit.location == .applePhotos)
    }
  }

  @Test("Previously blocked secondary catches up under current filters without duplicate revisions")
  func filteredCatchUp() async throws {
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: temp) }
    let inventory = try PhotosInventoryStore(path: ":memory:")
    let journal = try PublicationJournal(path: ":memory:")
    let staging = StagingManager(
      rootURL: temp.appendingPathComponent("Stage"),
      minFreeBytes: 100_000, maxUsageBytes: 5_000_000, freeBytesProvider: { _ in 2_000_000_000 })
    let first = AtomicFilesystemDestination(
      id: "one", name: "First", rootURL: temp.appendingPathComponent("One"))
    let second = AtomicFilesystemDestination(
      id: "two", name: "Second", rootURL: temp.appendingPathComponent("Two"))
    let library = MockPhotosLibraryProvider()
    func makeAsset(_ id: String, hidden: Bool) -> PhotosAssetDescriptor {
      let asset = PhotosAssetDescriptor(
        localIdentifier: id, creationDate: Date(timeIntervalSince1970: 100),
        mediaType: "image", isHidden: hidden,
        resources: [
          PhotosResourceDescriptor(
            resourceID: id, kind: .originalPhoto,
            archivedFilename: "original.jpg", originalFilename: id + ".jpg", uti: "public.jpeg")
        ])
      library.upsertAsset(asset, componentPayloads: ["original.jpg": Data(id.utf8)])
      return asset
    }
    let visible = makeAsset("asset", hidden: false)
    let hidden = makeAsset("private", hidden: true)
    let blocked = PhotosRelayPipeline(
      library: library, inventoryStore: inventory, journal: journal,
      stagingManager: staging, primaryDestination: first,
      config: PhotosPipelineConfig(enabled: true, excludeHidden: false))
    let initial = try await blocked.runBoundedBackfill()
    #expect(initial.revisionsCreated == 2)
    let resumed = PhotosRelayPipeline(
      library: library, inventoryStore: inventory, journal: journal,
      stagingManager: staging, primaryDestination: second, secondaryDestinations: [first],
      config: PhotosPipelineConfig(enabled: true, excludeHidden: true))
    let result = try await resumed.runBoundedBackfill()
    #expect(result.secondaryDeliveriesSucceeded == 0)
    let original = try await first.readLatestPointer(
      relativeAssetDir: visible.relativeArchiveDirectory)
    let copy = try await second.readLatestPointer(
      relativeAssetDir: visible.relativeArchiveDirectory)
    let excluded = try await second.readLatestPointer(
      relativeAssetDir: hidden.relativeArchiveDirectory)
    #expect(original != nil)
    #expect(original?.currentRevision == copy?.currentRevision)
    #expect(excluded == nil)
    let again = try await resumed.runBoundedBackfill()
    #expect(again.revisionsCreated == 0)
    #expect(again.secondaryDeliveriesSucceeded == 0)
  }
}

extension CopyRoutePolicyTests {
  @Test("Legacy implicit primary is pinned before edits and modern missing choices stay missing")
  func migration() throws {
    var original = connections(3)
    original.photos.enabled = true
    original.destinations[0].enabled = false
    original.photos.secondaryDestinationIDs = ["1", "2"]
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    let modern = try encoder.encode(original)
    let explicit = try decoder.decode(MultiRelayConfig.self, from: modern)
    #expect(explicit.activeDestinations(for: .photos).isEmpty)
    var contents = try #require(JSONSerialization.jsonObject(with: modern) as? [String: Any])
    contents.removeValue(forKey: "routePolicy")
    var legacy = try decoder.decode(
      MultiRelayConfig.self, from: JSONSerialization.data(withJSONObject: contents))
    #expect(legacy.primaryID(for: .photos) == "1")
    #expect(legacy.photos.secondaryDestinationIDs == ["2"])
    legacy.destinations.reverse()
    let saved = try decoder.decode(MultiRelayConfig.self, from: encoder.encode(legacy))
    #expect(saved.primaryID(for: .photos) == "1")
    contents["routePolicy"] = NSNull()
    #expect(throws: DecodingError.self) {
      try decoder.decode(
        MultiRelayConfig.self, from: JSONSerialization.data(withJSONObject: contents))
    }
  }

  @Test("A reopened live copy resumes only after the last block, manual pauses stay paused")
  func catchUpEligibility() {
    var blocked = connections(3)
    blocked.setRoute(true, from: .photos, to: "1")
    blocked.destinations[1].enabled = false
    blocked.routePolicy.readDisabled.insert(.photos)
    var enabled = blocked
    enabled.destinations[1].enabled = true
    #expect(!enabled.needsPhotoCatchUp(after: blocked, manuallyPaused: false))
    var restored = enabled
    restored.routePolicy.readDisabled.remove(.photos)
    #expect(restored.needsPhotoCatchUp(after: enabled, manuallyPaused: false))
    #expect(!restored.needsPhotoCatchUp(after: enabled, manuallyPaused: true))
    var offline = restored
    offline.destinations[1].enabled = false
    #expect(restored.needsPhotoCatchUp(after: offline, manuallyPaused: false))
    restored.photos.liveWatchEnabled = false
    #expect(!restored.needsPhotoCatchUp(after: blocked, manuallyPaused: false))
    restored.photos.primaryDestinationID = "missing"
    restored.photos.secondaryDestinationIDs = ["2"]
    #expect(restored.activeDestinations(for: .photos).isEmpty)
  }
}
