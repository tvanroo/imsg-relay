import Foundation
import RelayCore
import Testing

@Suite("Archive flow rules")
struct ArchiveRoutingTests {
  private var config: MultiRelayConfig {
    MultiRelayConfig(destinations: [
      DestinationConfig(id: "drive", name: "Family", kind: .localVolume),
      DestinationConfig(id: "server", name: "Family", kind: .immich),
      DestinationConfig(id: "spare", name: "Spare", kind: .smbNAS),
    ])
  }

  @Test("One source can have multiple copies and one store can receive several sources")
  func routing() {
    var value = config
    value.selectPrimary("server", for: .photos)
    value.photos.secondaryDestinationIDs = ["drive", "spare"]
    value.selectPrimary("drive", for: .notes)
    #expect(value.routes(.photos, to: "drive"))
    #expect(value.routes(.notes, to: "drive"))
    #expect(!value.routes(.notes, to: "server"))
    value.selectPrimary("drive", for: .photos)
    #expect(value.photos.secondaryDestinationIDs == ["spare"])
    #expect(!value.routes(.photos, to: "server"))
  }

  @Test("Changing the primary archive never transfers assistant permissions to another server")
  func independentLibrary() throws {
    var value = config
    let endpoint = NetworkShareEndpoint(label: "test", shareURL: "https://example.com")
    value.destinations[1].immichEndpoints = [endpoint]
    value.destinations.append(
      DestinationConfig(id: "second", name: "Second", kind: .immich, immichEndpoints: [endpoint]))
    value.selectPrimary("server", for: .photos)
    value.pinAssistantLibrary()
    value.selectPrimary("second", for: .photos)
    #expect(value.assistantImmichDestination?.id == "server")
    value = try JSONDecoder().decode(MultiRelayConfig.self, from: JSONEncoder().encode(value))
    value.destinations[1].enabled = false
    #expect(value.assistantImmichDestination == nil)
    value.removeStorage("server")
    #expect(value.assistantImmichDestination == nil)
    #expect(value.activePrimary(for: .photos)?.id == "second")
  }

  @Test("Missing and disabled destinations never redirect to another enabled account")
  func failClosed() {
    var value = config
    value.selectPrimary("server", for: .photos)
    value.photos.enabled = true
    value.photos.secondaryDestinationIDs = ["drive"]
    value.destinations[1].enabled = false
    #expect(value.activePrimary(for: .photos) == nil)
    value.removeStorage("server")
    #expect(!value.photos.enabled)
    #expect(value.photos.primaryDestinationID == nil)
    #expect(value.activePrimary(for: .photos) == nil)
    #expect(value.photos.secondaryDestinationIDs == ["drive"])
  }

  @Test("Immich only accepts media, including when a saved policy predates validation")
  func compatible() {
    var value = config
    for source in ArchiveSource.allCases where source != .photos {
      value.selectPrimary("drive", for: source)
      value.selectPrimary("server", for: source)
      #expect(value.primaryID(for: source) == "drive")
      value.setArchiveEnabled(true, for: source)
    }
    value.additionalSources.notesDestinationID = "server"
    #expect(value.activePrimary(for: .notes) == nil)
    value.removeStorage("drive")
    #expect(!value.isEnabled(.contacts))
    #expect(!value.isEnabled(.voiceMemos))
  }
}
