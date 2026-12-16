import Commander
import Foundation
import RelayCore
import Testing

@testable import imsg

@Suite("Saved archive routes in the relay CLI")
struct RelayArchiveCommandTests {
  private func parsed(_ args: [String]) throws -> ParsedValues {
    try CommandParser(signature: RelayCommand.spec.signature).parse(arguments: args)
  }

  private func config() -> MultiRelayConfig {
    MultiRelayConfig(destinations: [
      DestinationConfig(
        id: "other", name: "Unselected", kind: .localVolume, rootPath: "/tmp/other"),
      DestinationConfig(id: "a", name: "Primary", kind: .smbNAS, rootPath: "/tmp/a"),
      DestinationConfig(id: "b", name: "Second", kind: .smbNAS, rootPath: "/tmp/b"),
      DestinationConfig(
        id: "i", name: "Photos", kind: .immich,
        immichEndpoints: [.init(label: "local", shareURL: "https://example.invalid")]),
    ])
  }

  private func sources(_ cfg: MultiRelayConfig, _ args: [String] = [], status: Bool = false) throws
    -> [RelayCommand.SourceCopy]
  {
    try RelayCommand.sourceCopies(
      values: parsed(["sources", status ? "status" : "run"] + args), config: cfg, status: status)
  }

  private func photo(_ cfg: MultiRelayConfig, _ args: [String] = [], action: String = "backfill")
    throws -> DestinationConfig?
  {
    try RelayCommand.photoStorage(
      values: parsed(["photos", action] + args), config: cfg, action: action)
  }

  @Test("No implicit storage selection and no source cross-delivery")
  func selectedCopies() throws {
    var cfg = config()
    #expect(throws: ParsedValuesError.self) { _ = try sources(cfg) }
    #expect(throws: ParsedValuesError.self) { _ = try photo(cfg) }
    cfg.setRoute(true, from: .notes, to: "a")
    cfg.setRoute(true, from: .notes, to: "b")
    cfg.setRoute(true, from: .contacts, to: "b")
    let copies = try sources(cfg)
    #expect(copies.map(\.destination.id) == ["a", "b"])
    #expect(copies[0].sources == [.notes])
    #expect(copies[1].sources == [.notes, .contacts])
    #expect(try sources(cfg, ["--dest", "/tmp/a/"]).first?.sources == [.notes])
    #expect(try sources(cfg, ["--dest-id", "b"]).count == 1)
    for id in ["other", "i", "missing"] {
      #expect(throws: ParsedValuesError.self) { _ = try sources(cfg, ["--dest-id", id]) }
    }
    cfg.routePolicy.paused.insert(.init(from: .notes, to: .storage("a")))
    cfg.setArchiveEnabled(false, for: .contacts)
    #expect(try sources(cfg).map(\.destination.id) == ["b"])
    #expect(try sources(cfg).first?.sources == [.notes])
    #expect(try sources(cfg, status: true).count == 2)
    cfg.routePolicy.writeDisabled.insert(.storage("b"))
    #expect(throws: ParsedValuesError.self) { _ = try sources(cfg) }
  }

  @Test(
    "Photo exports require an active route. Manual import requires its own direction and scope.")
  func photoDirections() throws {
    var cfg = config()
    cfg.setRoute(true, from: .photos, to: "a")
    cfg.setRoute(true, from: .photos, to: "b")
    #expect(try photo(cfg)?.id == "a")
    #expect(try photo(cfg, ["--dest-id", "b"])?.id == "b")
    cfg.routePolicy.sourceRefusals.insert(.init(from: .photos, to: .storage("a")))
    for action in ["pilot", "backfill", "reconcile"] {
      #expect(throws: ParsedValuesError.self) { _ = try photo(cfg, action: action) }
      #expect(throws: ParsedValuesError.self) {
        _ = try photo(cfg, ["--dest", "/tmp/a"], action: action)
      }
    }
    #expect(try photo(cfg, ["--dest-id", "b"])?.id == "b")
    cfg.setArchiveEnabled(false, for: .photos)
    #expect(throws: ParsedValuesError.self) { _ = try photo(cfg, ["--dest-id", "b"]) }
    let args = ["--dest-id", "i"]
    #expect(throws: ParsedValuesError.self) { _ = try photo(cfg, args, action: "two-way-sync") }
    cfg.destinations[3].immichTwoWayFavorites = true
    #expect(try photo(cfg, args, action: "two-way-sync")?.id == "i")
    cfg.routePolicy.destinationRefusals.insert(.init(from: .storage("i"), to: .photos))
    #expect(throws: ParsedValuesError.self) { _ = try photo(cfg, args, action: "two-way-sync") }
  }

  @Test("Explicit overrides cannot redirect saved routes or reuse their credentials")
  func overrides() throws {
    var cfg = config()
    cfg.setRoute(true, from: .photos, to: "i")
    cfg.setRoute(true, from: .notes, to: "a")
    for args in [
      ["--dest", "/tmp/unlisted"], ["--endpoint", "smb://example.invalid/share"],
      ["--immich-url", "https://example.invalid"], ["--subpath", "other"],
      ["--immich-api-key-env", "SYNTHETIC"], ["--dest-id", "a", "--dest", "/tmp/b"],
      ["--dest-id", "i", "--dest-id", "a"],
    ] {
      #expect(throws: (any Error).self) { _ = try photo(cfg, args) }
      #expect(throws: (any Error).self) { _ = try sources(cfg, args) }
    }
    cfg.destinations[2].rootPath = "/tmp/a"
    #expect(throws: ParsedValuesError.self) { _ = try sources(cfg, ["--dest", "/tmp/a"]) }
    cfg.destinations[2].id = "a"
    #expect(throws: ParsedValuesError.self) { _ = try sources(cfg, ["--dest-id", "a"]) }
    #expect(throws: ParsedValuesError.self) { _ = try photo(cfg) }
  }

  @Test("Removing the final storage connection does not turn a paused route into a one-off")
  func removedDestination() throws {
    var cfg = MultiRelayConfig(destinations: [
      DestinationConfig(id: "a", name: "Backup", kind: .smbNAS, rootPath: "/tmp/a")
    ])
    cfg.setRoute(true, from: .notes, to: "a")
    cfg.routePolicy.paused.insert(.init(from: .notes, to: .storage("a")))
    cfg.removeStorage("a")
    #expect(throws: ParsedValuesError.self) { _ = try sources(cfg, ["--dest", "/tmp/a"]) }
  }

  @Test("An unconfigured CLI still accepts an explicit one-time target")
  func explicitFirstRun() throws {
    var cfg = MultiRelayConfig()
    #expect(throws: ParsedValuesError.self) { _ = try sources(cfg) }
    #expect(throws: ParsedValuesError.self) { _ = try photo(cfg) }
    let args = ["--dest", "/tmp/one-off"]
    #expect(try sources(cfg, args).first?.sources == [.voiceMemos, .notes, .contacts])
    #expect(try photo(cfg, args) == nil)
    #expect(try photo(cfg, ["--immich-url", "https://example.invalid"]) == nil)
    cfg.routePolicy.readDisabled = [.notes, .photos]
    #expect(try sources(cfg, args).first?.sources == [.voiceMemos, .contacts])
    #expect(throws: ParsedValuesError.self) { _ = try photo(cfg, args) }
    cfg.additionalSources.notesDestinationID = "missing"
    #expect(throws: ParsedValuesError.self) { _ = try sources(cfg, args) }
  }
}
