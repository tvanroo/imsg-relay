import Foundation

#if os(macOS)
  @preconcurrency import Contacts
#endif

public struct ResolvedContactCard: Sendable, Equatable {
  public let fullName: String?
  public let givenName: String?
  public let familyName: String?
  public let emails: [String]
  public let phones: [String]
  public let rawHandle: String
  public let normalizedHandle: String

  public init(
    fullName: String?,
    givenName: String? = nil,
    familyName: String? = nil,
    emails: [String] = [],
    phones: [String] = [],
    rawHandle: String,
    normalizedHandle: String
  ) {
    self.fullName = fullName
    self.givenName = givenName
    self.familyName = familyName
    self.emails = emails
    self.phones = phones
    self.rawHandle = rawHandle
    self.normalizedHandle = normalizedHandle
  }

  public var primaryEmail: String? {
    emails.first { !$0.lowercased().hasSuffix("@imessage.local") } ?? emails.first
  }

  public var displayLabel: String {
    if let fullName, !fullName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return fullName
    }
    return rawHandle
  }

  /// Best RFC 2822 email address for natural Gmail display & agent searchability.
  /// If the contact has a real email in Apple Contacts, uses it so Gmail links their
  /// contact card and agents searching `from:name@domain.com` find both emails and texts.
  public var rfcEmailAddress: String {
    if let email = primaryEmail, !email.isEmpty {
      return email
    }
    if normalizedHandle.contains("@") {
      return normalizedHandle
    }
    let safeLocal =
      normalizedHandle
      .replacingOccurrences(of: "+", with: "")
      .filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_") }
    let localPart = safeLocal.isEmpty ? "unknown" : safeLocal
    return "\(localPart)@imessage.local"
  }

  /// Display name formatted for RFC 2822 headers.
  public var rfcDisplayName: String {
    if let fullName, !fullName.isEmpty {
      if primaryEmail != nil || normalizedHandle.contains("@") {
        return fullName
      }
      return "\(fullName) (\(normalizedHandle))"
    }
    return rawHandle
  }
}

public protocol ContactDirectoryProviding: Sendable {
  func resolve(handle: String) -> ResolvedContactCard
  func reload()
}

public final class AppleContactsDirectory: ContactDirectoryProviding, @unchecked Sendable {
  private let lock = NSLock()
  private let normalizer: RelayPhoneNormalizer
  private let defaultRegion: String
  private let authorized: @Sendable () -> Bool
  private var byHandle: [String: ResolvedContactCard] = [:]
  private var loaded = false
  private var lastLoadedAt: Date? = nil
  private let refreshTTL: TimeInterval = 300

  public init(
    defaultRegion: String = "US",
    normalizer: RelayPhoneNormalizer = RelayPhoneNormalizer()
  ) {
    self.defaultRegion = defaultRegion
    self.normalizer = normalizer
    self.authorized = { AppleContactsDirectory.isAuthorized }
  }

  init(cachedCards: [String: ResolvedContactCard], authorized: @escaping @Sendable () -> Bool) {
    self.defaultRegion = "US"
    self.normalizer = RelayPhoneNormalizer()
    self.authorized = authorized
    self.byHandle = cachedCards
    self.loaded = true
    self.lastLoadedAt = Date()
  }

  private func canReadContacts() -> Bool {
    guard authorized() else {
      lock.lock()
      byHandle.removeAll()
      loaded = false
      lastLoadedAt = nil
      lock.unlock()
      return false
    }
    return true
  }

  public var indexedHandleCount: Int {
    guard canReadContacts() else { return 0 }
    lock.lock()
    defer { lock.unlock() }
    return byHandle.count
  }

  public static var isAuthorized: Bool {
    #if os(macOS)
      return CNContactStore.authorizationStatus(for: .contacts) == .authorized
    #else
      return false
    #endif
  }

  public func reload() {
    #if os(macOS)
      guard canReadContacts() else { return }
      let store = CNContactStore()
      let keys: [CNKeyDescriptor] = [
        CNContactGivenNameKey as CNKeyDescriptor,
        CNContactFamilyNameKey as CNKeyDescriptor,
        CNContactOrganizationNameKey as CNKeyDescriptor,
        CNContactNicknameKey as CNKeyDescriptor,
        CNContactPhoneNumbersKey as CNKeyDescriptor,
        CNContactEmailAddressesKey as CNKeyDescriptor,
      ]
      let request = CNContactFetchRequest(keysToFetch: keys)
      var index: [String: ResolvedContactCard] = [:]
      do {
        try store.enumerateContacts(with: request) { contact, _ in
          let fullName = Self.formatName(contact)
          let emails = contact.emailAddresses
            .map { String($0.value).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
          let phones = contact.phoneNumbers
            .map {
              self.normalizer.normalizePhone(
                $0.value.stringValue, defaultRegion: self.defaultRegion)
            }
            .filter { !$0.isEmpty }
          let uniqueEmails = Self.dedupePreservingOrder(emails)
          let uniquePhones = Self.dedupePreservingOrder(phones)

          for phone in uniquePhones {
            index[phone] = ResolvedContactCard(
              fullName: fullName,
              givenName: contact.givenName.isEmpty ? nil : contact.givenName,
              familyName: contact.familyName.isEmpty ? nil : contact.familyName,
              emails: uniqueEmails,
              phones: uniquePhones,
              rawHandle: phone,
              normalizedHandle: phone
            )
          }
          for email in uniqueEmails {
            index[email] = ResolvedContactCard(
              fullName: fullName,
              givenName: contact.givenName.isEmpty ? nil : contact.givenName,
              familyName: contact.familyName.isEmpty ? nil : contact.familyName,
              emails: uniqueEmails,
              phones: uniquePhones,
              rawHandle: email,
              normalizedHandle: email
            )
          }
        }
      } catch {
        // Never install a partial index. Drop the old index on revocation.
        _ = canReadContacts()
        return
      }
      guard canReadContacts() else { return }
      lock.lock()
      byHandle = index
      loaded = true
      lastLoadedAt = Date()
      lock.unlock()
    #endif
  }

  public func resolve(handle: String) -> ResolvedContactCard {
    let normalized = normalizer.normalizeHandle(handle, defaultRegion: defaultRegion)
    // Never keep using cached contact metadata for the duration of the TTL
    // when macOS access has been withdrawn.
    if canReadContacts() {
      lock.lock()
      let isStale = lastLoadedAt.map { Date().timeIntervalSince($0) > refreshTTL } ?? true
      let needsLoad = !loaded || isStale
      lock.unlock()
      if needsLoad { reload() }
      lock.lock()
      let cached = byHandle[normalized]
      lock.unlock()
      if let cached, canReadContacts() {
        return ResolvedContactCard(
          fullName: cached.fullName,
          givenName: cached.givenName,
          familyName: cached.familyName,
          emails: cached.emails,
          phones: cached.phones,
          rawHandle: handle,
          normalizedHandle: normalized
        )
      }
    }

    let isEmail = normalized.contains("@")
    return ResolvedContactCard(
      fullName: nil,
      emails: isEmail ? [normalized] : [],
      phones: isEmail ? [] : (normalized.isEmpty ? [] : [normalized]),
      rawHandle: handle,
      normalizedHandle: normalized
    )
  }

  #if os(macOS)
    public static func requestAccessIfNeeded() async -> Bool {
      let status = CNContactStore.authorizationStatus(for: .contacts)
      switch status {
      case .authorized:
        return true
      case .notDetermined:
        let store = CNContactStore()
        return (try? await store.requestAccess(for: .contacts)) ?? false
      default:
        return false
      }
    }

    private static func formatName(_ contact: CNContact) -> String? {
      let parts = [contact.givenName, contact.familyName]
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
      if !parts.isEmpty {
        return parts.joined(separator: " ")
      }
      let org = contact.organizationName.trimmingCharacters(in: .whitespacesAndNewlines)
      if !org.isEmpty { return org }
      let nick = contact.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
      return nick.isEmpty ? nil : nick
    }
  #endif

  private static func dedupePreservingOrder(_ items: [String]) -> [String] {
    var seen = Set<String>()
    var out: [String] = []
    for item in items where seen.insert(item).inserted {
      out.append(item)
    }
    return out
  }
}

public struct AppleContactRecord: Sendable, Equatable {
  public let identifier: String
  public let fullName: String?
  public let givenName: String?
  public let familyName: String?
  public let phones: [String]
  public let emails: [String]

  public init(
    identifier: String,
    fullName: String?,
    givenName: String? = nil,
    familyName: String? = nil,
    phones: [String] = [],
    emails: [String] = []
  ) {
    self.identifier = identifier
    self.fullName = fullName
    self.givenName = givenName
    self.familyName = familyName
    self.phones = phones
    self.emails = emails
  }
}

public protocol AppleContactsWriting: Sendable {
  func listContacts(defaultRegion: String) throws -> [AppleContactRecord]
  func appendValues(
    contactIdentifier: String,
    newPhones: [String],
    newEmails: [String]
  ) throws
  func createContact(
    givenName: String?,
    familyName: String?,
    fullName: String,
    phones: [String],
    emails: [String]
  ) throws
}

public struct LiveAppleContactsWriter: AppleContactsWriting {
  private let normalizer: RelayPhoneNormalizer

  public init(normalizer: RelayPhoneNormalizer = RelayPhoneNormalizer()) {
    self.normalizer = normalizer
  }

  public func listContacts(defaultRegion: String) throws -> [AppleContactRecord] {
    #if os(macOS)
      guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else {
        return []
      }
      let store = CNContactStore()
      let keys: [CNKeyDescriptor] = [
        CNContactIdentifierKey as CNKeyDescriptor,
        CNContactGivenNameKey as CNKeyDescriptor,
        CNContactFamilyNameKey as CNKeyDescriptor,
        CNContactOrganizationNameKey as CNKeyDescriptor,
        CNContactNicknameKey as CNKeyDescriptor,
        CNContactPhoneNumbersKey as CNKeyDescriptor,
        CNContactEmailAddressesKey as CNKeyDescriptor,
      ]
      let request = CNContactFetchRequest(keysToFetch: keys)
      var results: [AppleContactRecord] = []
      try store.enumerateContacts(with: request) { contact, _ in
        let parts = [contact.givenName, contact.familyName]
          .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
          .filter { !$0.isEmpty }
        let fullName: String? = {
          if !parts.isEmpty { return parts.joined(separator: " ") }
          let org = contact.organizationName.trimmingCharacters(in: .whitespacesAndNewlines)
          if !org.isEmpty { return org }
          let nick = contact.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
          return nick.isEmpty ? nil : nick
        }()
        let phones = contact.phoneNumbers
          .map { normalizer.normalizePhone($0.value.stringValue, defaultRegion: defaultRegion) }
          .filter { !$0.isEmpty }
        let emails = contact.emailAddresses
          .map { String($0.value).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
          .filter { !$0.isEmpty }
        results.append(
          AppleContactRecord(
            identifier: contact.identifier,
            fullName: fullName,
            givenName: contact.givenName.isEmpty ? nil : contact.givenName,
            familyName: contact.familyName.isEmpty ? nil : contact.familyName,
            phones: phones,
            emails: emails
          ))
      }
      return results
    #else
      return []
    #endif
  }

  public func appendValues(
    contactIdentifier: String,
    newPhones: [String],
    newEmails: [String]
  ) throws {
    #if os(macOS)
      guard !newPhones.isEmpty || !newEmails.isEmpty else { return }
      let store = CNContactStore()
      let keys: [CNKeyDescriptor] = [
        CNContactPhoneNumbersKey as CNKeyDescriptor,
        CNContactEmailAddressesKey as CNKeyDescriptor,
      ]
      let contact = try store.unifiedContact(withIdentifier: contactIdentifier, keysToFetch: keys)
      guard let mutable = contact.mutableCopy() as? CNMutableContact else { return }
      for phone in newPhones {
        mutable.phoneNumbers.append(
          CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: phone)))
      }
      for email in newEmails {
        mutable.emailAddresses.append(
          CNLabeledValue(label: CNLabelWork, value: email as NSString))
      }
      let saveRequest = CNSaveRequest()
      saveRequest.update(mutable)
      try store.execute(saveRequest)
    #endif
  }

  public func createContact(
    givenName: String?,
    familyName: String?,
    fullName: String,
    phones: [String],
    emails: [String]
  ) throws {
    #if os(macOS)
      let store = CNContactStore()
      let contact = CNMutableContact()
      if let givenName, !givenName.isEmpty {
        contact.givenName = givenName
        contact.familyName = familyName ?? ""
      } else {
        let split = fullName.split(separator: " ", maxSplits: 1)
        contact.givenName = split.first.map(String.init) ?? fullName
        if split.count > 1 {
          contact.familyName = String(split[1])
        }
      }
      contact.phoneNumbers = phones.map {
        CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: $0))
      }
      contact.emailAddresses = emails.map {
        CNLabeledValue(label: CNLabelWork, value: $0 as NSString)
      }
      let saveRequest = CNSaveRequest()
      saveRequest.add(contact, toContainerWithIdentifier: nil)
      try store.execute(saveRequest)
    #endif
  }
}

public final class InMemoryContactsDirectory: ContactDirectoryProviding, @unchecked Sendable {
  private let cards: [String: ResolvedContactCard]
  private let normalizer = RelayPhoneNormalizer()

  public init(cards: [ResolvedContactCard]) {
    var map: [String: ResolvedContactCard] = [:]
    for card in cards {
      map[card.normalizedHandle] = card
      for phone in card.phones { map[phone] = card }
      for email in card.emails { map[email.lowercased()] = card }
    }
    self.cards = map
  }

  public func reload() {}

  public func resolve(handle: String) -> ResolvedContactCard {
    let normalized = normalizer.normalizeHandle(handle)
    if let found = cards[normalized] {
      return ResolvedContactCard(
        fullName: found.fullName,
        givenName: found.givenName,
        familyName: found.familyName,
        emails: found.emails,
        phones: found.phones,
        rawHandle: handle,
        normalizedHandle: normalized
      )
    }
    let isEmail = normalized.contains("@")
    return ResolvedContactCard(
      fullName: nil,
      emails: isEmail ? [normalized] : [],
      phones: isEmail ? [] : (normalized.isEmpty ? [] : [normalized]),
      rawHandle: handle,
      normalizedHandle: normalized
    )
  }
}
