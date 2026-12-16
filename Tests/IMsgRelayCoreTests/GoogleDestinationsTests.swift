import Foundation
import Testing

@testable import IMsgRelayCore

@Suite("Google destination policies")
struct GoogleDestinationsTests {
  private func fixture(email: String = "test@example.net") -> GoogleDestination {
    var destination = GoogleDestination(name: "Synthetic", isEnabled: true)
    destination.config.userEmail = email
    destination.config.oauthClientID = "test-client"
    destination.config.relayIMessages = true
    destination.config.includedChatIdentifiers = ["synthetic-chat"]
    return destination
  }

  private func withStore(_ body: (GoogleDestinationsStore) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("destinations.json")
    try body(GoogleDestinationsStore(fileURL: file, primaryEmail: "primary@example.net"))
  }

  @Test("Additional accounts have no implicit source, attachment, contact or client access")
  func defaults() throws {
    var destination = GoogleDestination()
    #expect(!destination.isEnabled)
    #expect(!destination.reusePrimaryClient)
    #expect(!destination.hasMessages)
    #expect(!destination.hasContacts)
    #expect(!destination.config.enableTwoWayContactSync)
    #expect(!destination.config.relayOtherAttachments)
    #expect(!destination.config.relayImages)
    #expect(destination.config.restrictToSelectedServices)
    #expect(destination.config.filterMode == .allowlist)
    #expect(destination.config.includedHandles.isEmpty)
    #expect(destination.config.includedChatIdentifiers.isEmpty)
    destination.config.relaySMS = true
    #expect(destination.hasMessages)
    #expect(!destination.isEnabled)
    try GoogleDestinationsStore.validate([destination], primaryEmail: "")
  }

  @Test("Editing display preferences preserves the ledger. A different account never shares it.")
  func isolation() throws {
    let original = fixture()
    var renamed = original
    renamed.name = "Changed"
    renamed.config.userEmail = "  TEST@EXAMPLE.NET "
    renamed.config.rootLabel = "New label"
    #expect(renamed.stateDatabase == original.stateDatabase)
    #expect(renamed.keychainService == original.keychainService)
    #expect(!original.stateDatabase.path.contains(original.config.userEmail))
    #expect(!original.keychainService.contains(original.config.userEmail))
    #expect(original.stateDatabase != RelayPaths.stateDatabase)
    #expect(original.keychainService != KeychainStore.defaultService)
    var changed = original
    changed.config.userEmail = "other@example.net"
    for other in [changed, fixture()] {
      #expect(other.stateDatabase != original.stateDatabase)
      #expect(other.keychainService != original.keychainService)
    }
    try withStore { store in
      let directory = store.fileURL.deletingLastPathComponent()
      func ledger(_ destination: GoogleDestination) throws -> RelayStore {
        let key = destination.stateDatabase.deletingLastPathComponent().lastPathComponent
        return try RelayStore(path: directory.appendingPathComponent(key + ".sqlite").path)
      }
      try ledger(original).setLastProcessedRowID(123)
      #expect(try ledger(renamed).lastProcessedRowID() == 123)
      #expect(try ledger(changed).lastProcessedRowID() == nil)
    }
  }

  @Test("The first save is explicit and failed updates preserve the last valid document")
  func persistence() throws {
    try withStore { store in
      #expect(try store.load().isEmpty)
      #expect(!FileManager.default.fileExists(atPath: store.fileURL.path))
      var first = fixture()
      first.reusePrimaryClient = true
      let second = fixture(email: "second@example.net")
      try store.save([first, second])
      #expect(try store.load() == [first, second])
      let attrs = try FileManager.default.attributesOfItem(atPath: store.fileURL.path)
      #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
      let json = try String(contentsOf: store.fileURL, encoding: .utf8)
      for key in [
        "accessToken", "refreshToken", "clientSecret", "keychainService", "stateDatabase",
      ] {
        #expect(!json.contains(key))
      }
      #expect(throws: GoogleDestinationError.duplicateID) { try store.save([first, first]) }
      #expect(throws: GoogleDestinationError.duplicateAccount) {
        try store.save([fixture(email: " Primary@example.net ")])
      }
      #expect(try store.load() == [first, second])
      let newPrimary = GoogleDestinationsStore(
        fileURL: store.fileURL, primaryEmail: first.config.userEmail)
      #expect(throws: GoogleDestinationError.duplicateAccount) { try newPrimary.load() }
      try store.save([second])
      #expect(try store.load() == [second])
    }
  }

  @Test("Duplicate accounts include consumer Gmail delivery aliases")
  func duplicateAddress() throws {
    let original = fixture(email: "abc.def@gmail.com")
    let alias = fixture(email: " ABCDEF+tag@googlemail.com ")
    #expect(throws: GoogleDestinationError.duplicateAccount) {
      try GoogleDestinationsStore.validate([original, alias], primaryEmail: "")
    }
    try GoogleDestinationsStore.validate(
      [fixture(email: "a.b@example.com"), fixture(email: "ab@example.com")], primaryEmail: "")
  }

  @Test("A destination must have an account, client, source, and valid routing policy")
  func requiredSelections() throws {
    func reject(_ reason: GoogleDestinationError, mutate: (inout RelayConfig) -> Void) {
      var account = fixture()
      mutate(&account.config)
      #expect(throws: reason) { try GoogleDestinationsStore.validate([account], primaryEmail: "") }
    }
    reject(.missingAccount) { $0.userEmail = "@" }
    reject(.missingAccount) { $0.userEmail = "" }
    reject(.missingClient) { $0.oauthClientID = "  " }
    reject(.missingSources) { $0.relayIMessages = false }
    reject(.missingLabel) { $0.rootLabel = " " }
    reject(.missingAllowlist) { $0.includedChatIdentifiers = ["  "] }
    reject(.incompletePolicy) { $0.restrictToSelectedServices = false }
    reject(.incompletePolicy) { $0.sameSenderBatchWindowSeconds = Int.max }
    reject(.incompletePolicy) { $0.contactSyncIntervalMinutes = Int.max }
    reject(.twoWaySync) { $0.enableTwoWayContactSync = true }
    var contacts = fixture()
    contacts.config.relayIMessages = false
    contacts.config.includedChatIdentifiers = []
    contacts.config.enableContactEnrichmentSync = true
    #expect(!contacts.hasMessages)
    #expect(contacts.hasContacts)
    try GoogleDestinationsStore.validate([contacts], primaryEmail: "")
    contacts.config.contactGroupLabel = ""
    #expect(throws: GoogleDestinationError.missingLabel) {
      try GoogleDestinationsStore.validate([contacts], primaryEmail: "")
    }
  }

  @Test("Corrupt or incomplete data never inherits permissive primary settings")
  func malformed() throws {
    try withStore { store in
      try store.save([fixture()])
      let data = try Data(contentsOf: store.fileURL)
      let document = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
      let accounts = try #require(document["destinations"] as? [[String: Any]])
      var destination = try #require(accounts.first)
      let config = try #require(destination["config"] as? [String: Any])
      for field in [
        "relaySMS", "filterMode", "excludedHandles", "relayImages", "enableContactEnrichmentSync",
      ] {
        var incomplete = config
        incomplete.removeValue(forKey: field)
        destination["config"] = incomplete
        let invalid: [String: Any] = ["version": 1, "destinations": [destination]]
        try JSONSerialization.data(withJSONObject: invalid).write(to: store.fileURL)
        #expect(throws: GoogleDestinationError.incompletePolicy) { try store.load() }
      }
      var future = document
      future["version"] = 2
      try JSONSerialization.data(withJSONObject: future).write(to: store.fileURL)
      #expect(throws: GoogleDestinationError.unsupportedVersion) { try store.load() }
      try Data("{}".utf8).write(to: store.fileURL)
      #expect(throws: DecodingError.self) { try store.load() }
    }
  }
}
