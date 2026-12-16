import Foundation
import Testing

@testable import RelayMCP

@Test("Pairing audit entries mask challenges both at creation and during first load")
func pairingAuditMigration() throws {
  let dir = try MCPTestFixtures.makeTempDir()
  defer { try? FileManager.default.removeItem(at: dir) }
  let file = dir.appendingPathComponent("s.json")
  let entry = CloudPairingAuditEntry(
    id: "grant", pairCode: "old-marker", clientId: "sample", origin: "example.invalid",
    sources: [.messages], pairedAtEpoch: 100)
  #expect(entry.pairCode == "••••")
  let json = """
    {"serverEpoch":7,"preserve":"extra","pairingAuditLog":[
      {"id":"grant","pairCode":"old-marker","clientId":"sample","origin":"example.invalid",
       "sources":["messages"],"pairedAtEpoch":100}
    ]}
    """
  try Data(json.utf8).write(to: file)
  let store = idStore(dir)
  #expect(!store.lastLoadWasCorrupt)
  #expect(store.snapshot().pairingAuditLog == [entry])
  let stored = try MCPJSONValue.parse(Data(contentsOf: file))
  #expect(stored["preserve"] == .string("extra"))
  #expect(stored["serverEpoch"] == .int(7))
  #expect(stored["pairingAuditLog"]?.arrayValue?.first?["pairCode"] == .string("••••"))
  #expect(try !stored.serializedString().contains("old-marker"))
  #expect(try !MCPJSONValue.fromEncodable(entry).serializedString().contains("old-marker"))
}
