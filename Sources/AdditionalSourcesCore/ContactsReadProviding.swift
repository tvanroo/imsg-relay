import Foundation
import IMsgRelayCore

// The assistant receives a narrow reader. It has no access to vCard export or contact writes.
public protocol ContactsReadProviding: Sendable {
  func authorizationGranted() -> Bool
  func assistantContacts(identifiers: Set<String>?, limit: Int, deadline: ContinuousClock.Instant)
    throws -> [AppleContactRecord]
}

#if os(macOS)
  @preconcurrency import Contacts

  public struct LiveAssistantContactsProvider: ContactsReadProviding {
    private let defaultRegion: String
    private let normalizer = RelayPhoneNormalizer()
    public init(defaultRegion: String = "US") { self.defaultRegion = defaultRegion }

    public func authorizationGranted() -> Bool {
      CNContactStore.authorizationStatus(for: .contacts) == .authorized
    }

    public func assistantContacts(
      identifiers: Set<String>?, limit: Int, deadline: ContinuousClock.Instant
    ) throws -> [AppleContactRecord] {
      try Task.checkCancellation()
      guard limit > 0, identifiers?.isEmpty != true, authorizationGranted() else { return [] }
      guard ContinuousClock.now < deadline else { throw CancellationError() }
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
      if let identifiers {
        request.predicate = CNContact.predicateForContacts(withIdentifiers: identifiers.sorted())
      }
      var result: [AppleContactRecord] = []
      try CNContactStore().enumerateContacts(with: request) { contact, stop in
        guard !Task.isCancelled, ContinuousClock.now < deadline, result.count < limit else {
          stop.pointee = true
          return
        }
        let names = [contact.givenName, contact.familyName].map {
          $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
        let fallback = contact.organizationName.trimmingCharacters(in: .whitespacesAndNewlines)
        let fullName =
          names.isEmpty
          ? (fallback.isEmpty ? contact.nickname : fallback) : names.joined(separator: " ")
        // Include one overflow value so the projection can report truncation.
        let phones = contact.phoneNumbers.prefix(6).map { field -> String in
          let raw = field.value.stringValue
          guard raw.utf8.count <= 128, raw.allSatisfy({ $0.isNumber || " +().-".contains($0) })
          else { return "" }
          return normalizer.normalizePhone(raw, defaultRegion: defaultRegion)
        }
        let emails = contact.emailAddresses.prefix(6).map { field -> String in
          let email = String(field.value)
          return email.utf8.count <= 320 ? email.lowercased() : ""
        }
        result.append(
          AppleContactRecord(
            identifier: contact.identifier, fullName: fullName,
            givenName: contact.givenName, familyName: contact.familyName, phones: phones,
            emails: emails))
        if result.count >= limit { stop.pointee = true }
      }
      try Task.checkCancellation()
      guard ContinuousClock.now < deadline else { throw CancellationError() }
      return authorizationGranted() ? result : []
    }
  }
#endif
