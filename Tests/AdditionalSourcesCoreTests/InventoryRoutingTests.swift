import AdditionalSourcesCore
import Foundation
import RelayCore
import Testing

@Suite("Destination inventory upgrade")
struct InventoryRoutingTests {
  @Test("A clean installation has no legacy owner and redirected databases are rejected")
  func missingStore() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let config = MultiRelayConfig()
    try SourcesInventoryStore.migrateLegacyIfNeeded(config: config, directory: directory)
    #expect(!FileManager.default.fileExists(atPath: directory.path))
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
      at: directory.appendingPathComponent("sources-state.sqlite"),
      withDestinationURL: directory.appendingPathComponent("unknown.sqlite"))
    #expect(throws: CocoaError.self) {
      try SourcesInventoryStore.prepareLegacyMigration(config: config, directory: directory)
    }
  }

  @Test("Only original primaries inherit the relevant source, with no overwrite or replay")
  func migrate() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + " archive #")
    defer { try? FileManager.default.removeItem(at: directory) }
    let legacy = try SourcesInventoryStore(
      path: directory.appendingPathComponent("sources-state.sqlite").path)
    func record(_ store: SourcesInventoryStore, _ id: String, _ kind: PipelineKind, _ revision: Int)
      throws
    {
      try store.recordVerified(
        itemKey: id, sourceKind: kind, relativeDir: "saved/\(id)",
        revisionName: "revision-\(revision)", revisionNumber: revision,
        fingerprint: "digest-\(revision)")
    }
    try record(legacy, "n1", .appleNotes, 5)
    try record(legacy, "newer", .appleNotes, 6)
    try record(legacy, "m1", .voiceMemos, 7)
    try record(legacy, "c1", .contactsSnapshot, 2)
    try legacy.recordConflict(
      itemKey: "n2", sourceKind: .appleNotes, relativeDir: "saved/n2", revisionName: "conflict",
      revisionNumber: 2, fingerprint: "conflict")
    _ = try legacy.markMissingRetained(sourceKind: .voiceMemos, seenKeys: [])
    var config = MultiRelayConfig(destinations: [
      .init(id: "old", name: "Archive", kind: .localVolume, enabled: false),
      .init(id: "new", name: "Archive", kind: .localVolume),
      .init(id: "audio", name: "Audio", kind: .smbNAS),
    ])
    config.selectPrimary("old", for: .notes)
    config.selectPrimary("audio", for: .voiceMemos)
    config.additionalSources.notesSecondaryDestinationIDs = ["new"]
    let old = try SourcesInventoryStore(destinationID: "old", directory: directory)
    try record(old, "newer", .appleNotes, 8)
    try SourcesInventoryStore.prepareLegacyMigration(config: config, directory: directory)
    config.selectPrimary("new", for: .notes)
    config.selectPrimary("new", for: .contacts)
    try SourcesInventoryStore.migrateLegacyIfNeeded(config: config, directory: directory)
    let other = try SourcesInventoryStore(destinationID: "new", directory: directory)
    let audio = try SourcesInventoryStore(destinationID: "audio", directory: directory)
    #expect(try old.item(key: "n1") == legacy.item(key: "n1"))
    #expect(try old.item(key: "newer")?.currentRevisionNumber == 8)
    #expect(try old.item(key: "n2")?.status == .conflict)
    #expect(try old.item(key: "m1") == nil)
    #expect(try audio.item(key: "m1")?.status == .sourceDeletedRetained)
    #expect(try other.item(key: "c1") == nil)
    #expect(try other.item(key: "n1") == nil)
    try record(legacy, "later", .appleNotes, 9)
    try SourcesInventoryStore.migrateLegacyIfNeeded(config: config, directory: directory)
    #expect(try old.item(key: "later") == nil)
    #expect(try other.item(key: "later") == nil)
    #expect(try legacy.item(key: "newer")?.currentRevisionNumber == 6)
  }
}
