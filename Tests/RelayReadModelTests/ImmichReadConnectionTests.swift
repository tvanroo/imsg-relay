import Foundation
import RelayCore
import Testing

@testable import RelayReadModel

@Suite("Immich read-only library identity")
struct ImmichReadConnectionTests {
  private let asset = "19e2a317-0618-4564-b8b6-97b513c21fe7"

  private var config: MultiRelayConfig {
    let endpoints = ["https://photos.example.test", "https://photos-backup.example.test"].map {
      NetworkShareEndpoint(label: "Fixture", shareURL: $0)
    }
    var value = MultiRelayConfig(destinations: [
      DestinationConfig(id: "library", name: "Fixture", kind: .immich, immichEndpoints: endpoints)
    ])
    value.assistantLibrary = .immich("library")
    return value
  }

  private func connection(
    _ config: MultiRelayConfig, credential: String = "fixture", preferred: String? = nil
  )
    throws -> ImmichReadConnection
  {
    try ImmichReadConnection(
      config: config, provider: StaticImmichCredentialProvider(credential), preferred: preferred)
  }

  @Test func oldReferenceCannotBeReusedAcrossLibraries() throws {
    var saved = config
    let original = try connection(saved)
    let key = original.recordKey(asset)
    #expect(original.assetID(key) == asset)
    #expect(original.assetID(asset) == nil)
    #expect(original.assetID("../" + key) == nil)
    #expect(original.assetID(original.recordKey(String(repeating: "a", count: 36))) == nil)
    let changed = try connection(saved, credential: "changed fixture")
    #expect(changed.assetID(key) == nil)
    #expect(
      ImmichReadConnection.cursorQuery("lake", scope: changed.scope)
        != ImmichReadConnection.cursorQuery("lake", scope: original.scope))
    saved.assistantLibrary = .disabled
    #expect(throws: MCPErrorPayload.sourceDenied()) { try connection(saved) }
    saved.assistantLibrary = .immich("library")
    #expect(try connection(saved).assetID(key) == nil)
  }

  @Test func routingPreferenceAndCosmeticEditsKeepReferencesUsable() throws {
    var saved = config
    let primary = try connection(saved)
    let key = primary.recordKey(asset)
    saved.destinations[0].name = "Renamed"
    let secondary = try connection(saved, preferred: primary.baseURLs.last)
    #expect(secondary.baseURLs.first == primary.baseURLs.last)
    #expect(secondary.assetID(key) == asset)
    let codec = MCPTokenCodec()
    let token = try codec.encodeItemID(
      source: .immich, rawRecordKey: key, caller: .local, policyVersion: 1)
    let decoded = try codec.decodeItemID(
      token, expectedSource: .immich, expectedCaller: .local, expectedPolicyVersion: 1)
    #expect(decoded.keyMatch == .exact(key))
    #expect(!token.contains(asset))
    #expect(!token.contains(primary.scope))
  }

  @Test func invalidServerLocationsNeverBecomeRequestBases() {
    for url in [
      "", "https://example.test?extra", "https://example.test#fragment",
      "https://user@example.test",
    ] {
      var saved = config
      saved.destinations[0].immichEndpoints = [
        NetworkShareEndpoint(label: "Fixture", shareURL: url)
      ]
      saved.assistantLibrary = .immich("library")
      #expect(throws: MCPErrorPayload.sourceDenied()) { try connection(saved) }
    }
  }
}
