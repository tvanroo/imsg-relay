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
  case appendToApple(
    contactIdentifier: String,
    existingName: String,
    addedPhones: [String],
    addedEmails: [String]
  )
  case createInApple(displayName: String, phones: [String], emails: [String])
  case cleanupAliases(resourceName: String, existingName: String, removedAliases: [String])
  case skip(handle: String, reason: String)

  public var id: String {
    switch self {
    case .appendToExisting(let res, _, let phones, let emails, _):
      return "append:\(res):\(phones.joined(separator: ",")):\(emails.joined(separator: ","))"
    case .createNew(let card, _):
      return "create:\(card.normalizedHandle)"
    case .appendToApple(let cid, _, let phones, let emails):
      return "apple-append:\(cid):\(phones.joined(separator: ",")):\(emails.joined(separator: ","))"
    case .createInApple(let name, let phones, let emails):
      return
        "apple-create:\(name):\(phones.joined(separator: ",")):\(emails.joined(separator: ","))"
    case .cleanupAliases(let res, _, let removed):
      return "cleanup:\(res):\(removed.joined(separator: ","))"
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
      return "Apple → Google: Append to \"\(name)\" (\(parts.joined(separator: "; ")))"
    case .createNew(let card, let group):
      return
        "Apple → Google: Create \"\(card.displayLabel)\" (\(card.normalizedHandle)) in \"\(group)\""
    case .appendToApple(_, let name, let phones, let emails):
      var parts: [String] = []
      if !phones.isEmpty { parts.append("phones: \(phones.joined(separator: ", "))") }
      if !emails.isEmpty { parts.append("emails: \(emails.joined(separator: ", "))") }
      return "Google → Apple: Append to \"\(name)\" (\(parts.joined(separator: "; ")))"
    case .createInApple(let name, let phones, let emails):
      var parts: [String] = []
      if !phones.isEmpty { parts.append(phones.joined(separator: ", ")) }
      if !emails.isEmpty { parts.append(emails.joined(separator: ", ")) }
      return "Google → Apple: Create \"\(name)\" (\(parts.joined(separator: "; ")))"
    case .cleanupAliases(_, let name, let removed):
      return
        "Google Cleanup: Remove placeholder \(removed.joined(separator: ", ")) from \"\(name)\" (real email now exists)"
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
    self.appendedCount =
      actions.filter {
        switch $0 {
        case .appendToExisting, .appendToApple: return true
        default: return false
        }
      }.count
    self.createdCount =
      actions.filter {
        switch $0 {
        case .createNew, .createInApple: return true
        default: return false
        }
      }.count
    self.skippedCount =
      actions.filter {
        if case .skip = $0 { return true }
        return false
      }.count
  }
}

/// Non-destructive contact enrichment sync between Apple/iCloud Contacts and Google Contacts.
/// Phase 1 (Apple -> Google): scoped to handles seen in iMessage threads.
/// Phase 2 (Google -> Apple, optional via `enableTwoWayContactSync`): enriches or adds named
/// Google Contacts into Apple/iCloud Contacts (never writing `@imessage.local` aliases).
public struct ContactSyncEngine: Sendable {
  private let peopleClient: any PeopleAPIClient
  private let contactsDirectory: any ContactDirectoryProviding
  private let appleWriter: any AppleContactsWriting
  private let store: RelayStore
  private let normalizer: RelayPhoneNormalizer

  public init(
    peopleClient: any PeopleAPIClient,
    contactsDirectory: any ContactDirectoryProviding,
    appleWriter: any AppleContactsWriting = LiveAppleContactsWriter(),
    store: RelayStore,
    normalizer: RelayPhoneNormalizer = RelayPhoneNormalizer()
  ) {
    self.peopleClient = peopleClient
    self.contactsDirectory = contactsDirectory
    self.appleWriter = appleWriter
    self.store = store
    self.normalizer = normalizer
  }

  public func runSync(
    handles: [String],
    config: RelayConfig,
    dryRun: Bool
  ) async throws -> ContactSyncReport {
    guard config.enableContactEnrichmentSync else { throw RelaySourceError.contactsDisabled }
    try Task.checkCancellation()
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
      guard !norm.isEmpty, !normalizer.isShortCode(raw), !ownHandles.contains(norm) else {
        continue
      }
      if seen.insert(norm).inserted {
        uniqueNormalized.append(norm)
      }
    }

    try Task.checkCancellation()
    let googleContacts = try await peopleClient.listConnections(clientID: config.oauthClientID)
    try Task.checkCancellation()

    // Index Google Contacts by normalized phone and normalized email
    var googleByPhone: [String: GooglePersonRecord] = [:]
    var googleByEmail: [String: GooglePersonRecord] = [:]
    // Keep every matching resource on added accounts. A household phone
    // number may belong to several people, even if one email is unique.
    var resourcesByPhone: [String: Set<String>] = [:]
    var resourcesByEmail: [String: Set<String>] = [:]
    func index(_ person: GooglePersonRecord) {
      for phone in person.phones {
        let norm = normalizer.normalizePhone(phone, defaultRegion: config.defaultRegion)
        guard !norm.isEmpty else { continue }
        googleByPhone[norm] = person
        if config.restrictToSelectedServices {
          resourcesByPhone[norm, default: []].insert(person.resourceName)
        }
      }
      for email in person.emails {
        let norm = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !norm.isEmpty else { continue }
        googleByEmail[norm] = person
        if config.restrictToSelectedServices {
          resourcesByEmail[norm, default: []].insert(person.resourceName)
        }
      }
    }
    for person in googleContacts { index(person) }

    var actions: [ContactSyncAction] = []
    var groupResourceName: String? = nil
    var processedGoogleResources = Set<String>()
    var processedAppleCards = Set<String>()

    for handle in uniqueNormalized {
      try Task.checkCancellation()
      let card = contactsDirectory.resolve(handle: handle)

      // Skip handles that don't have a real name in Apple Contacts
      guard let fullName = card.fullName,
        !fullName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else {
        actions.append(.skip(handle: handle, reason: "unnamed_in_apple_contacts"))
        continue
      }

      // Avoid processing the same Apple Contact card twice in one run (e.g. phone + email handles)
      let cardKey =
        "\(fullName.lowercased())|\(card.phones.sorted().joined(separator: ","))|\(card.emails.sorted().joined(separator: ","))"
      guard processedAppleCards.insert(cardKey).inserted else {
        continue
      }

      let fingerprint = Self.fingerprint(
        for: card, bridgePhoneOnly: config.bridgePhoneOnlyContactsWithAlias)
      if !dryRun, let cached = try store.syncedContact(for: handle),
        cached.fingerprintHash == fingerprint
      {
        actions.append(.skip(handle: handle, reason: "unchanged_since_last_sync"))
        continue
      }

      // Look for an existing Google Contact matching ANY phone or email on this Apple Contact card
      var matchedPerson: GooglePersonRecord? = nil
      var matches = Set<String>()
      for phone in card.phones {
        let key = normalizer.normalizePhone(phone, defaultRegion: config.defaultRegion)
        if let found = googleByPhone[key] {
          matchedPerson = found
          if !config.restrictToSelectedServices { break }
          matches.formUnion(resourcesByPhone[key] ?? [])
        }
      }
      if config.restrictToSelectedServices || matchedPerson == nil {
        for email in card.emails {
          let key = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
          if let found = googleByEmail[key] {
            matchedPerson = found
            if !config.restrictToSelectedServices { break }
            matches.formUnion(resourcesByEmail[key] ?? [])
          }
        }
      }
      if matches.count > 1 || matches.contains("") {
        actions.append(.skip(handle: handle, reason: "ambiguous_google_contact"))
        continue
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

        let missingPhones = card.phones.filter {
          !existingNormPhones.contains(
            normalizer.normalizePhone($0, defaultRegion: config.defaultRegion))
        }
        var desiredEmails = card.emails
        if !existingHasRealEmail, let alias = desiredBridgeAlias {
          desiredEmails.append(alias)
        }
        let missingEmails = desiredEmails.filter {
          !existingNormEmails.contains(
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }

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
          try Task.checkCancellation()
          let updated = try await peopleClient.appendContactValues(
            person: existing,
            newPhones: missingPhones,
            newEmails: missingEmails,
            clientID: config.oauthClientID
          )
          index(updated)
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
            try Task.checkCancellation()
            groupResourceName = try await peopleClient.ensureContactGroup(
              name: config.contactGroupLabel,
              clientID: config.oauthClientID
            )
          }
          try Task.checkCancellation()
          let created = try await peopleClient.createContact(
            givenName: card.givenName,
            familyName: card.familyName,
            fullName: fullName,
            phones: card.phones,
            emails: createEmails,
            groupResourceName: groupResourceName,
            clientID: config.oauthClientID
          )
          index(created)
          try store.upsertSyncedContact(
            handleNormalized: handle,
            googleResourceName: created.resourceName,
            fingerprintHash: fingerprint
          )
        }
      }
    }

    // Phase 2 (Optional Two-Way): Google Contacts -> Apple/iCloud Contacts
    // Never writes `@imessage.local` aliases or unnamed records into Apple Contacts.
    if config.enableTwoWayContactSync {
      try Task.checkCancellation()
      let appleRecords = try appleWriter.listContacts(defaultRegion: config.defaultRegion)
      var appleByPhone: [String: AppleContactRecord] = [:]
      var appleByEmail: [String: AppleContactRecord] = [:]
      var appleByName: [String: AppleContactRecord] = [:]
      for rec in appleRecords {
        for p in rec.phones { appleByPhone[p] = rec }
        for e in rec.emails { appleByEmail[e.lowercased()] = rec }
        if let name = rec.fullName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
          !name.isEmpty
        {
          appleByName[name] = rec
        }
      }

      var updatedAppleIDs = Set<String>()
      for person in googleContacts {
        guard let displayName = person.displayName?.trimmingCharacters(in: .whitespacesAndNewlines),
          !displayName.isEmpty
        else { continue }

        let gPhones = person.phones
          .map { normalizer.normalizePhone($0, defaultRegion: config.defaultRegion) }
          .filter { !$0.isEmpty && !ownHandles.contains($0) }
        let gEmails = person.emails
          .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
          .filter { !$0.isEmpty && !$0.hasSuffix("@imessage.local") && !ownHandles.contains($0) }
        guard !gPhones.isEmpty || !gEmails.isEmpty else { continue }

        var matchedApple: AppleContactRecord? = nil
        for p in gPhones {
          if let found = appleByPhone[p] {
            matchedApple = found
            break
          }
        }
        if matchedApple == nil {
          for e in gEmails {
            if let found = appleByEmail[e] {
              matchedApple = found
              break
            }
          }
        }
        if matchedApple == nil {
          matchedApple = appleByName[displayName.lowercased()]
        }

        if let existing = matchedApple {
          guard updatedAppleIDs.insert(existing.identifier).inserted else { continue }
          let existingPhones = Set(existing.phones)
          let existingEmails = Set(existing.emails.map { $0.lowercased() })
          let missingPhones = gPhones.filter { !existingPhones.contains($0) }
          let missingEmails = gEmails.filter { !existingEmails.contains($0) }
          guard !missingPhones.isEmpty || !missingEmails.isEmpty else { continue }

          actions.append(
            .appendToApple(
              contactIdentifier: existing.identifier,
              existingName: existing.fullName ?? displayName,
              addedPhones: missingPhones,
              addedEmails: missingEmails
            ))
          if !dryRun {
            try Task.checkCancellation()
            try appleWriter.appendValues(
              contactIdentifier: existing.identifier,
              newPhones: missingPhones,
              newEmails: missingEmails
            )
          }
        } else if !config.updateExistingContactsOnly {
          actions.append(
            .createInApple(displayName: displayName, phones: gPhones, emails: gEmails)
          )
          if !dryRun {
            try Task.checkCancellation()
            try appleWriter.createContact(
              givenName: nil,
              familyName: nil,
              fullName: displayName,
              phones: gPhones,
              emails: gEmails
            )
          }
        }
      }

      if !dryRun {
        contactsDirectory.reload()
      }
    }

    // Adding an account grants enrichment, never blanket cleanup of unrelated
    // Google contacts. Only the legacy account has historical alias remediation.
    guard !config.restrictToSelectedServices else {
      return ContactSyncReport(actions: actions, dryRun: dryRun)
    }

    // Phase 3: Remediation cleanup — strip legacy `@imessage.local` aliases from any Google Contact
    // that now has a real email address, so synthetic addresses only persist while no real email exists.
    var cleanedGoogleResources = Set<String>()
    let currentGoogleContacts = Array(
      Dictionary(
        (googleContacts + Array(googleByPhone.values) + Array(googleByEmail.values)).map {
          ($0.resourceName, $0)
        },
        uniquingKeysWith: { _, latest in latest }
      ).values
    )
    for person in currentGoogleContacts {
      guard cleanedGoogleResources.insert(person.resourceName).inserted else { continue }
      let syntheticAliases = person.emails.filter {
        $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasSuffix("@imessage.local")
      }
      let realEmails = person.emails.filter {
        !$0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasSuffix(
          "@imessage.local")
      }
      guard !syntheticAliases.isEmpty && !realEmails.isEmpty else { continue }

      actions.append(
        .cleanupAliases(
          resourceName: person.resourceName,
          existingName: person.displayName ?? person.resourceName,
          removedAliases: syntheticAliases
        ))
      if !dryRun {
        try Task.checkCancellation()
        _ = try await peopleClient.removeSyntheticAliases(
          person: person,
          aliasesToRemove: syntheticAliases,
          clientID: config.oauthClientID
        )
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
