import Foundation
import RelayCore
import Testing

@Suite("Immich assistant library selection")
struct AssistantLibraryTests {
  private func config() -> MultiRelayConfig {
    let libraries = ["a", "b"].map { id in
      DestinationConfig(
        id: id, name: "Library", kind: .immich,
        immichEndpoints: [.init(label: "LAN", shareURL: "https://\(id).example")])
    }
    var value = MultiRelayConfig(destinations: libraries)
    value.selectPrimary("b", for: .photos)
    value.photos.enabled = true
    return value
  }

  private func roundTrip(_ value: MultiRelayConfig) throws -> MultiRelayConfig {
    try JSONDecoder().decode(MultiRelayConfig.self, from: JSONEncoder().encode(value))
  }

  @Test func migrationPinsOriginalLibraryBeforeArchiveEdits() throws {
    var value = try roundTrip(config())
    #expect(value.assistantLibrary == .immich("b"))
    #expect(value.assistantLibraryGeneration == nil)
    value.selectPrimary("a", for: .photos)
    value.destinations.reverse()
    value.destinations[0].name = "Renamed"
    value.destinations[0].immichEndpoints[0].shareURL += "/"
    value.destinations[0].immichSyncTags.toggle()
    value.destinations[1].immichAllowSelfSignedTLS.toggle()
    value = try roundTrip(value)
    #expect(value.assistantImmichDestination?.id == "b")
    #expect(value.assistantLibraryGeneration == nil)
    #expect(value.activePrimary(for: .photos)?.id == "a")
  }

  @Test func changingAndRestoringSelectionNeverReusesAGeneration() throws {
    var value = try roundTrip(config())
    var seen = Set<UUID>()
    for next in [AssistantLibrarySelection.immich("a"), .immich("b"), .disabled, .immich("b")] {
      value.assistantLibrary = next
      let generation = try #require(value.assistantLibraryGeneration)
      #expect(seen.insert(generation).inserted)
      value.assistantLibrary = next
      value = try roundTrip(value)
      #expect(value.assistantLibrary == next)
      #expect(value.assistantLibraryGeneration == generation)
    }
    value.removeStorage("b")
    #expect(value.assistantLibrary == .disabled)
    #expect(!seen.contains(try #require(value.assistantLibraryGeneration)))
  }

  @Test func editingAConnectionStopsSharingWithoutReroutingTheArchive() throws {
    let original = try roundTrip(config())
    let changes: [(inout DestinationConfig) -> Void] = [
      { $0.immichEndpoints[0].shareURL = "https://different.example" },
      { $0.immichEndpoints.append(.init(label: "Other", shareURL: "https://other.example")) },
      { $0.immichAllowSelfSignedTLS.toggle() },
      { $0.keychainAccount = "other" },
      { $0.enabled = false },
    ]
    for change in changes {
      var value = original
      change(&value.destinations[1])
      #expect(value.assistantLibrary == .disabled)
      #expect(value.assistantLibraryGeneration != nil)
      value.destinations[1] = original.destinations[1]
      let restored = try roundTrip(value)
      #expect(restored.assistantImmichDestination == nil)
      #expect(restored.activePrimary(for: .photos)?.id == "b")
      #expect(restored.routePolicy == original.routePolicy)
    }
  }

  @Test func ambiguousOrMissingSelectionCannotRedirect() throws {
    var value = config()
    value.destinations.append(value.destinations[1])
    #expect(value.assistantImmichDestination == nil)
    let migrated = try roundTrip(value)
    #expect(migrated.assistantLibrary == .disabled)
    var selected = try roundTrip(config())
    selected.assistantLibrary = .immich("missing")
    #expect(selected.assistantImmichDestination == nil)
    selected.assistantLibrary = nil
    #expect(selected.assistantImmichDestination == nil)
    let decoded = try roundTrip(selected)
    #expect(decoded.assistantLibrary == .disabled)
  }

  @Test func replacingCredentialStopsSharingBeforeKeyWrite() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = MultiRelayConfigStore(
      fileURL: directory.appendingPathComponent("config.json"),
      legacyConfigURL: directory.appendingPathComponent("legacy.json"),
      legacyStateDBURL: directory.appendingPathComponent("legacy.sqlite"))
    let before = try roundTrip(config())
    try store.save(before)
    let expected = before.assistantLibraryState
    let unchanged = try store.prepareForCredentialChange(
      account: "a", in: before, checking: expected)
    #expect(unchanged == nil)
    #expect(try store.load() == before)
    let stop = try store.prepareForCredentialChange(account: "b", in: before, checking: expected)
    // Simulate an interrupted or failed credential update. Do not write a secret.
    let saved = try store.load()
    #expect(saved == stop)
    #expect(saved.assistantLibrary == .disabled)
    #expect(saved.assistantLibraryGeneration != before.assistantLibraryGeneration)
    #expect(saved.activePrimary(for: .photos)?.id == "b")
    #expect(throws: DestinationError.self) {
      _ = try store.prepareForCredentialChange(account: "b", in: before, checking: expected)
    }
  }

  @Test func staleSettingsCannotReinstateSharing() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = MultiRelayConfigStore(
      fileURL: directory.appendingPathComponent("config.json"),
      legacyConfigURL: directory.appendingPathComponent("legacy.json"),
      legacyStateDBURL: directory.appendingPathComponent("legacy.sqlite"))
    let before = try roundTrip(config())
    try store.save(before)
    var after = before
    after.assistantLibrary = .disabled
    try store.save(after, checking: before.assistantLibraryState)
    #expect(throws: DestinationError.self) {
      try store.save(before, checking: before.assistantLibraryState)
    }
    let saved = try store.load()
    #expect(saved.assistantLibrary == .disabled)
    #expect(saved.assistantLibraryGeneration == after.assistantLibraryGeneration)
  }
}
