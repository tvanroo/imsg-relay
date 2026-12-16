import Foundation
import IMsgCore
import Testing

@testable import IMsgRelayCore

extension IMsgRelayCoreTests {
  // MARK: - Contact Enrichment Sync Tests

  private actor MockPeopleClient: PeopleAPIClient {
    var connections: [GooglePersonRecord]
    var appendedCalls: [(String, [String], [String])] = []
    var createdCalls: [(String, [String], [String], String?)] = []
    var removedAliasCalls: [(String, [String])] = []

    init(connections: [GooglePersonRecord]) {
      self.connections = connections
    }

    func listConnections(clientID: String) async throws -> [GooglePersonRecord] {
      connections
    }

    func ensureContactGroup(name: String, clientID: String) async throws -> String {
      "contactGroups/imsg-relay-group"
    }

    func appendContactValues(
      person: GooglePersonRecord,
      newPhones: [String],
      newEmails: [String],
      clientID: String
    ) async throws -> GooglePersonRecord {
      appendedCalls.append((person.resourceName, newPhones, newEmails))
      return GooglePersonRecord(
        resourceName: person.resourceName,
        etag: "etag-updated",
        displayName: person.displayName,
        emails: person.emails + newEmails,
        phones: person.phones + newPhones
      )
    }

    func removeSyntheticAliases(
      person: GooglePersonRecord,
      aliasesToRemove: [String],
      clientID: String
    ) async throws -> GooglePersonRecord {
      removedAliasCalls.append((person.resourceName, aliasesToRemove))
      let removeSet = Set(aliasesToRemove.map { $0.lowercased() })
      return GooglePersonRecord(
        resourceName: person.resourceName,
        etag: "etag-cleaned",
        displayName: person.displayName,
        emails: person.emails.filter { !removeSet.contains($0.lowercased()) },
        phones: person.phones
      )
    }

    func createContact(
      givenName: String?,
      familyName: String?,
      fullName: String,
      phones: [String],
      emails: [String],
      groupResourceName: String?,
      clientID: String
    ) async throws -> GooglePersonRecord {
      createdCalls.append((fullName, phones, emails, groupResourceName))
      return GooglePersonRecord(
        resourceName: "people/new-\(fullName)",
        etag: "etag-new",
        displayName: fullName,
        emails: emails,
        phones: phones
      )
    }
  }

  @Test("Appends phone to existing Gmail contact matched by email without duplicating")
  func contactEnrichmentAppendsWithoutDuplicating() async throws {
    let steveApple = ResolvedContactCard(
      fullName: "Steve Smith",
      givenName: "Steve",
      familyName: "Smith",
      emails: ["steve@company.com"],
      phones: ["+15551234567"],
      rawHandle: "+15551234567",
      normalizedHandle: "+15551234567"
    )
    let aliceApple = ResolvedContactCard(
      fullName: "Alice Jones",
      givenName: "Alice",
      familyName: "Jones",
      emails: [],
      phones: ["+15559876543"],
      rawHandle: "+15559876543",
      normalizedHandle: "+15559876543"
    )

    let directory = InMemoryContactsDirectory(cards: [steveApple, aliceApple])
    let existingSteveInGoogle = GooglePersonRecord(
      resourceName: "people/steve-123",
      etag: "etag-1",
      displayName: "Steve Smith",
      emails: ["steve@company.com"],
      phones: []
    )
    let mockPeople = MockPeopleClient(connections: [existingSteveInGoogle])
    let store = try RelayStore(path: ":memory:")
    let engine = ContactSyncEngine(
      peopleClient: mockPeople,
      contactsDirectory: directory,
      store: store
    )
    let config = RelayConfig(oauthClientID: "test-client", contactGroupLabel: "iMessage Relay")

    // 1. Dry run first: should plan 1 append (Steve), 1 create (Alice), 1 skip (unnamed)
    let dryReport = try await engine.runSync(
      handles: ["+15551234567", "+15559876543", "+15550009999"],
      config: config,
      dryRun: true
    )
    #expect(dryReport.appendedCount == 1)
    #expect(dryReport.createdCount == 1)
    #expect(dryReport.skippedCount == 1)
    #expect(await mockPeople.appendedCalls.isEmpty)
    #expect(await mockPeople.createdCalls.isEmpty)

    // 2. Real run: appends Steve's phone to people/steve-123 and creates Alice in group
    let liveReport = try await engine.runSync(
      handles: ["+15551234567", "+15559876543", "+15550009999"],
      config: config,
      dryRun: false
    )
    #expect(liveReport.appendedCount == 1)
    #expect(liveReport.createdCount == 1)
    let appends = await mockPeople.appendedCalls
    #expect(appends.count == 1)
    #expect(appends[0].0 == "people/steve-123")
    #expect(appends[0].1 == ["+15551234567"])
    #expect(appends[0].2.isEmpty)

    let creates = await mockPeople.createdCalls
    #expect(creates.count == 1)
    #expect(creates[0].0 == "Alice Jones")
    #expect(creates[0].2 == ["15559876543@imessage.local"])
    #expect(creates[0].3 == "contactGroups/imsg-relay-group")

    // Verify backwards-compatible config decoding when new keys are omitted
    let minimalJSON = Data("{\"userEmail\":\"alex@workspace.example\"}".utf8)
    let decodedConfig = try JSONDecoder().decode(RelayConfig.self, from: minimalJSON)
    #expect(decodedConfig.userEmail == "alex@workspace.example")
    #expect(decodedConfig.bridgePhoneOnlyContactsWithAlias == true)

    // 3. Re-run: both Steve & Alice should be skipped as unchanged
    let secondRun = try await engine.runSync(
      handles: ["+15551234567", "+15559876543"],
      config: config,
      dryRun: false
    )
    #expect(secondRun.appendedCount == 0)
    #expect(secondRun.createdCount == 0)
    #expect(secondRun.skippedCount == 2)
  }

  private final class MockAppleWriter: AppleContactsWriting, @unchecked Sendable {
    var records: [AppleContactRecord]
    var appended: [(String, [String], [String])] = []
    var created: [(String, [String], [String])] = []

    init(records: [AppleContactRecord]) {
      self.records = records
    }

    func listContacts(defaultRegion: String) throws -> [AppleContactRecord] {
      records
    }

    func appendValues(contactIdentifier: String, newPhones: [String], newEmails: [String]) throws {
      appended.append((contactIdentifier, newPhones, newEmails))
    }

    func createContact(
      givenName: String?, familyName: String?, fullName: String, phones: [String], emails: [String]
    ) throws {
      created.append((fullName, phones, emails))
    }
  }

  @Test("Two-way sync enriches Apple Contacts from Google Contacts and strips @imessage.local")
  func twoWaySyncEnrichesAppleContactsSafely() async throws {
    let existingAppleSam = AppleContactRecord(
      identifier: "apple-sam-1",
      fullName: "Sam Taylor",
      phones: ["+15550100300"],
      emails: []
    )
    let googleSam = GooglePersonRecord(
      resourceName: "people/sam-1",
      etag: "etag-sam",
      displayName: "Sam Taylor",
      emails: ["sam@example.com", "15550100300@imessage.local"],
      phones: ["+15550100300"]
    )
    let googleMorgan = GooglePersonRecord(
      resourceName: "people/morgan-1",
      etag: "etag-morgan",
      displayName: "Morgan Lee",
      emails: ["morgan@example.com"],
      phones: ["+15550100400"]
    )

    let mockPeople = MockPeopleClient(connections: [googleSam, googleMorgan])
    let mockApple = MockAppleWriter(records: [existingAppleSam])
    let directory = InMemoryContactsDirectory(cards: [])
    let store = try RelayStore(path: ":memory:")
    let engine = ContactSyncEngine(
      peopleClient: mockPeople,
      contactsDirectory: directory,
      appleWriter: mockApple,
      store: store
    )
    let config = RelayConfig(
      oauthClientID: "test-client",
      enableTwoWayContactSync: true
    )

    // Dry run: plans 1 Apple append + 1 Apple create without mutating Apple Contacts
    let dry = try await engine.runSync(handles: [], config: config, dryRun: true)
    #expect(dry.appendedCount == 1)
    #expect(dry.createdCount == 1)
    #expect(mockApple.appended.isEmpty)
    #expect(mockApple.created.isEmpty)

    // Live run: appends sam@example.com (NOT @imessage.local) to Sam and creates Morgan
    let live = try await engine.runSync(handles: [], config: config, dryRun: false)
    #expect(live.appendedCount == 1)
    #expect(live.createdCount == 1)
    #expect(mockApple.appended.count == 1)
    #expect(mockApple.appended[0].0 == "apple-sam-1")
    #expect(mockApple.appended[0].2 == ["sam@example.com"])
    #expect(mockApple.created.count == 1)
    #expect(mockApple.created[0].0 == "Morgan Lee")

    // Phase 3 cleanup: Sam now has a real email AND an @imessage.local alias -> alias removed!
    let cleanups = await mockPeople.removedAliasCalls
    #expect(cleanups.count == 1)
    #expect(cleanups[0].0 == "people/sam-1")
    #expect(cleanups[0].1 == ["15550100300@imessage.local"])
  }
}
