import CryptoKit
import Foundation

public enum ContactSyncAction: Sendable, Equatable, Identifiable {
  case appendToExisting(
    resourceName: String,
    existingName: String,
    addedPhones: [String],
    addedEmails: [String],
    card: ResolvedContactCard
  )
  case createNew(card: ResolvedContactCard, groupName: String)
  case skip(handle: String, reason: String)

  public var id: String {
    switch self {
    case .appendToExisting(let res, _, let phones, let emails, _):
      return "append:\(res):\(phones.joined(separator: ",")):\(emails.joined(separator: ","))"
    case .createNew(let card, _):
      return "create:\(card.normalizedHandle)"
    case .skip(let handle, let reason):
      return "skip:\(handle):\(reason)"
    }
  }

  public var summary: String {
    switch self {
    case .appendToExisting(_, let name, let phones, let emails, _):
      var parts: [String] = []
      if !phones.isEmpty { parts.append("phones: \(phones.joined(separator: ", "))") }
      if !emails.isEmpty { parts.append("emails: \(emails.joined(separator: ", "))") }
      return "Append to \"\(name)\" (\(parts.joined(separator: "; ")))"
    case .createNew(let card, let group):
      return "Create \"\(card.displayLabel)\" (\(card.normalizedHandle)) in group \"\(group)\""
    case .skip(let handle, let reason):
      return "Skip \(handle) (\(reason))"
    }
  }
}

public struct ContactSyncReport: Sendable, Equatable {
  public let actions: [ContactSyncAction]
  public let appendedCount: Int
  public let createdCount: Int
  public let skippedCount: Int
  public let dryRun: Bool

  public init(actions: [ContactSyncAction], dryRun: Bool) {
    self.actions = actions
    self.dryRun = dryRun
    self.appendedCount = actions.filter {
      if case .appendToExisting = $0 { return true }
      return false
    }.count
    self.createdCount = actions.filter {
      if case .createNew = $0 { return true }
      return false
    }.count
    self.skippedCount = actions.filter {
      if case .skip = $0 { return true }
      return false
    }.count
  }
}

/// Lightweight, non-destructive 1-way contact enrichment sync from Apple Contacts -> Google Contacts.
/// Scoped strictly to handles that appear in iMessage threads so it never dumps the whole Address Book
/// or collides with other sync tools.
public struct ContactSyncEngine: Sendable {
  private let peopleClient: any PeopleAPIClient
  private let contactsDirectory: any ContactDirectoryProviding
  private let store: RelayStore
  private let normalizer: RelayPhoneNormalizer

  public init(
    peopleClient: any PeopleAPIClient,
    contactsDirectory: any ContactDirectoryProviding,
    store: RelayStore,
    normalizer: RelayPhoneNormalizer = RelayPhoneNormalizer()
  ) {
    self.peopleClient = peopleClient
    self.contactsDirectory = contactsDirectory
    self.store = store
    self.normalizer = normalizer
  }

  public func runSync(
    handles: [String],
    config: RelayConfig,
    dryRun: Bool
  ) async throws -> ContactSyncReport {
    contactsDirectory.reload()

    // Collect own handles so we never create/duplicate a contact for the local user
    var ownHandles = Set<String>()
    if !config.userEmail.isEmpty {
      let ownCard = contactsDirectory.resolve(handle: config.userEmail)
      ownHandles.insert(config.userEmail.lowercased())
      for p in ownCard.phones { ownHandles.insert(p) }
      for e in ownCard.emails { ownHandles.insert(e.lowercased()) }
    }
    for h in config.myHandles {
      let norm = normalizer.normalizeHandle(h, defaultRegion: config.defaultRegion)
      if !norm.isEmpty { ownHandles.insert(norm) }
    }

    // Deduplicate handles after normalization
    var uniqueNormalized: [String] = []
    var seen = Set<String>()
    for raw in handles {
      let norm = normalizer.normalizeHandle(raw, defaultRegion: config.defaultRegion)
      guard !norm.isEmpty, !normalizer.isShortCode(raw), !ownHandles.contains(norm) else { continue }
      if seen.insert(norm).inserted {
        uniqueNormalized.append(norm)
      }
    }

    let googleContacts = try await peopleClient.listConnections(clientID: config.oauthClientID)

    // Index Google Contacts by normalized phone and normalized email
    var googleByPhone: [String: GooglePersonRecord] = [:]
    var googleByEmail: [String: GooglePersonRecord] = [:]
    for person in googleContacts {
      for phone in person.phones {
        let norm = normalizer.normalizePhone(phone, defaultRegion: config.defaultRegion)
        if !norm.isEmpty { googleByPhone[norm] = person }
      }
      for email in person.emails {
        let norm = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !norm.isEmpty { googleByEmail[norm] = person }
      }
    }

    var actions: [ContactSyncAction] = []
    var groupResourceName: String? = nil
    var processedGoogleResources = Set<String>()
    var processedAppleCards = Set<String>()

    for handle in uniqueNormalized {
      let card = contactsDirectory.resolve(handle: handle)

      // Skip handles that don't have a real name in Apple Contacts
      guard let fullName = card.fullName, !fullName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        actions.append(.skip(handle: handle, reason: "unnamed_in_apple_contacts"))
        continue
      }

      // Avoid processing the same Apple Contact card twice in one run (e.g. phone + email handles)
      let cardKey = "\(fullName.lowercased())|\(card.phones.sorted().joined(separator: ","))|\(card.emails.sorted().joined(separator: ","))"
      guard processedAppleCards.insert(cardKey).inserted else {
        continue
      }

      let fingerprint = Self.fingerprint(for: card, bridgePhoneOnly: config.bridgePhoneOnlyContactsWithAlias)
      if !dryRun, let cached = try store.syncedContact(for: handle),
        cached.fingerprintHash == fingerprint
      {
        actions.append(.skip(handle: handle, reason: "unchanged_since_last_sync"))
        continue
      }

      // Look for an existing Google Contact matching ANY phone or email on this Apple Contact card
      var matchedPerson: GooglePersonRecord? = nil
      for phone in card.phones {
        if let found = googleByPhone[phone] {
          matchedPerson = found
          break
        }
      }
      if matchedPerson == nil {
        for email in card.emails {
          if let found = googleByEmail[email.lowercased()] {
            matchedPerson = found
            break
          }
        }
      }

      // Compute phone-only `@imessage.local` bridge alias ONLY when the contact has no real email
      let desiredBridgeAlias: String? = {
        guard config.bridgePhoneOnlyContactsWithAlias, card.emails.isEmpty else { return nil }
        let candidate = card.rfcEmailAddress
        return candidate.hasSuffix("@imessage.local") ? candidate : nil
      }()

      if let existing = matchedPerson {
        guard processedGoogleResources.insert(existing.resourceName).inserted else {
          continue
        }
        let existingNormPhones = Set(
          existing.phones.map { normalizer.normalizePhone($0, defaultRegion: config.defaultRegion) }
        )
        let existingNormEmails = Set(
          existing.emails.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        )
        let existingHasRealEmail = existingNormEmails.contains { !$0.hasSuffix("@imessage.local") }

        let missingPhones = card.phones.filter { !existingNormPhones.contains($0) }
        var desiredEmails = card.emails
        if !existingHasRealEmail, let alias = desiredBridgeAlias {
          desiredEmails.append(alias)
        }
        let missingEmails = desiredEmails.filter { !existingNormEmails.contains($0.lowercased()) }

        if missingPhones.isEmpty && missingEmails.isEmpty {
          if !dryRun {
            try store.upsertSyncedContact(
              handleNormalized: handle,
              googleResourceName: existing.resourceName,
              fingerprintHash: fingerprint
            )
          }
          actions.append(.skip(handle: handle, reason: "already_complete"))
          continue
        }

        actions.append(
          .appendToExisting(
            resourceName: existing.resourceName,
            existingName: existing.displayName ?? fullName,
            addedPhones: missingPhones,
            addedEmails: missingEmails,
            card: card
          ))

        if !dryRun {
          let updated = try await peopleClient.appendContactValues(
            person: existing,
            newPhones: missingPhones,
            newEmails: missingEmails,
            clientID: config.oauthClientID
          )
          for p in updated.phones {
            googleByPhone[normalizer.normalizePhone(p, defaultRegion: config.defaultRegion)] = updated
          }
          for e in updated.emails {
            googleByEmail[e.lowercased()] = updated
          }
          try store.upsertSyncedContact(
            handleNormalized: handle,
            googleResourceName: updated.resourceName,
            fingerprintHash: fingerprint
          )
        }
      } else {
        if config.updateExistingContactsOnly {
          actions.append(.skip(handle: handle, reason: "create_disabled_existing_only"))
          continue
        }
        var createEmails = card.emails
        if let alias = desiredBridgeAlias {
          createEmails.append(alias)
        }
        actions.append(.createNew(card: card, groupName: config.contactGroupLabel))
        if !dryRun {
          if groupResourceName == nil && !config.contactGroupLabel.isEmpty {
            groupResourceName = try await peopleClient.ensureContactGroup(
              name: config.contactGroupLabel,
              clientID: config.oauthClientID
            )
          }
          let created = try await peopleClient.createContact(
            givenName: card.givenName,
            familyName: card.familyName,
            fullName: fullName,
            phones: card.phones,
            emails: createEmails,
            groupResourceName: groupResourceName,
            clientID: config.oauthClientID
          )
          for p in created.phones {
            googleByPhone[normalizer.normalizePhone(p, defaultRegion: config.defaultRegion)] = created
          }
          for e in created.emails {
            googleByEmail[e.lowercased()] = created
          }
          try store.upsertSyncedContact(
            handleNormalized: handle,
            googleResourceName: created.resourceName,
            fingerprintHash: fingerprint
          )
        }
      }
    }

    return ContactSyncReport(actions: actions, dryRun: dryRun)
  }

  private static func fingerprint(for card: ResolvedContactCard, bridgePhoneOnly: Bool) -> String {
    let raw = [
      card.fullName ?? "",
      card.phones.sorted().joined(separator: ","),
      card.emails.map { $0.lowercased() }.sorted().joined(separator: ","),
      bridgePhoneOnly ? "bridge:1" : "bridge:0",
    ].joined(separator: "|")
    let digest = SHA256.hash(data: Data(raw.utf8))
    return digest.map { String(format: "%02x", $0) }.joined()
  }
}
