import Foundation

#if os(macOS)
  @preconcurrency import Contacts
#endif

/// Contact lookups are limited to handles from already scoped, visible calls.
/// Never trust the historical name cached in the calls database.
struct CallHistoryContacts: Sendable {
  let authorized: @Sendable () -> Bool
  let matches: @Sendable (String) -> [String]

  static let disabled = Self(authorized: { false }, matches: { _ in [] })

  static var live: Self {
    #if os(macOS)
      Self(
        authorized: { CNContactStore.authorizationStatus(for: .contacts) == .authorized },
        matches: { handle in
          guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else { return [] }
          let predicate =
            handle.contains("@")
            ? CNContact.predicateForContacts(matchingEmailAddress: handle)
            : CNContact.predicateForContacts(matching: CNPhoneNumber(stringValue: handle))
          let keys = [CNContactFormatter.descriptorForRequiredKeys(for: .fullName)]
          guard
            let contacts = try? CNContactStore().unifiedContacts(
              matching: predicate, keysToFetch: keys),
            contacts.count == 1,
            let name = CNContactFormatter.string(from: contacts[0], style: .fullName)
          else { return [] }
          return [name]
        })
    #else
      .disabled
    #endif
  }

  func name(_ handle: String) -> String? {
    guard authorized() else { return nil }
    let names = matches(handle)
    guard names.count == 1, names[0].utf8.count <= 1024 else { return nil }
    let safe = ReaderPrivacy.clean(names[0])
    guard !safe.isEmpty, !safe.contains("@"), !safe.contains(where: \.isNumber) else { return nil }
    return truncateUTF8OrChars(safe, maxCharacters: 120).text
  }
}

struct CallHistoryVoicemail: Sendable {
  let identities: @Sendable ([String]) throws -> [String: String]
  let text: @Sendable (String, String) throws -> String?

  static let disabled = Self(identities: { _ in [:] }, text: { _, _ in nil })

  static var live: Self {
    #if os(macOS)
      Self(
        identities: { try VoicemailSource.live.identities(callIDs: $0) },
        text: { callID, expectedID in
          guard let message = try VoicemailSource.live.entry(callID: callID),
            message.id == expectedID
          else { return nil }
          return VoicemailTranscripts.shared.text(for: message)
        })
    #else
      .disabled
    #endif
  }
}
