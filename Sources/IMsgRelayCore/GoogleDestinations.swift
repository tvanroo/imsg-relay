import CryptoKit
import Foundation
import RelayCore

/// An additional Google account. The existing primary keeps its original
/// configuration, Keychain entries and state database.
public struct GoogleDestination: Identifiable, Codable, Equatable, Sendable {
  public let id: UUID
  public var name: String
  public var isEnabled: Bool
  public var reusePrimaryClient: Bool
  public var config: RelayConfig
  public var hasVoicemail = false
  /// Older builds used hasVoicemail for permission alone. A legacy permission never
  /// authorizes sending until the owner selects Voicemail or has existing consent.
  public var sendVoicemail = false

  public static var defaultConfig: RelayConfig {
    RelayConfig(
      accountType: .personal,
      relayIMessages: false,
      relaySMS: false,
      restrictToSelectedServices: true,
      filterMode: .allowlist,
      relayTapbacks: false,
      relayEditsAndUnsends: false,
      relayImages: false,
      relayOtherAttachments: false,
      enableContactEnrichmentSync: false,
      enableTwoWayContactSync: false,
      updateExistingContactsOnly: true,
      bridgePhoneOnlyContactsWithAlias: false
    )
  }

  public init(
    id: UUID = UUID(),
    name: String = "",
    isEnabled: Bool = false,
    reusePrimaryClient: Bool = false,
    config: RelayConfig = GoogleDestination.defaultConfig
  ) {
    self.id = id
    self.name = name
    self.isEnabled = isEnabled
    self.reusePrimaryClient = reusePrimaryClient
    self.config = config
    self.config.restrictToSelectedServices = true
  }

  /// Message formatting resolves participants even when contact sync is off.
  /// Never inject the address book when this destination cannot read Contacts.
  public func deliveryDirectory(
    _ directory: any ContactDirectoryProviding, policy: CopyRoutePolicy
  ) -> any ContactDirectoryProviding {
    guard policy.permits(from: .contacts, to: .google(id.uuidString)) else {
      return InMemoryContactsDirectory(cards: [])
    }
    return directory
  }

  public var hasMessages: Bool { config.relayIMessages || config.relaySMS }
  public var hasContacts: Bool { config.enableContactEnrichmentSync }

  public var usesIMAPForMessages: Bool {
    (hasMessages || hasVoicemail) && config.gmailTransport == .imapAppPassword
  }

  /// Whether this account requires a Google OAuth client (either Gmail API for messages,
  /// or non-restricted Contacts-only OAuth for contact enrichment).
  public var requiresGoogleOAuth: Bool {
    ((hasMessages || hasVoicemail) && config.gmailTransport == .gmailAPI) || hasContacts
  }

  /// Editing the display name must preserve access. Changing the recipient must
  /// never reuse another account's OAuth grants, thread IDs or delivery cursor.
  private var storageID: String {
    let email = config.userEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let fingerprint = SHA256.hash(data: Data(email.utf8)).map { String(format: "%02x", $0) }
      .joined()
    return id.uuidString.lowercased() + "-" + fingerprint
  }

  public var keychainService: String { "google-destination-" + storageID }

  public var stateDatabase: URL {
    RelayPaths.appSupportDirectory
      .appendingPathComponent("Google", isDirectory: true)
      .appendingPathComponent(storageID, isDirectory: true)
      .appendingPathComponent("state.sqlite")
  }

  // RelayConfig intentionally supplies permissive defaults for old primary
  // files. Never use those defaults when a secondary policy is incomplete.
  private enum PolicyKey: String, CodingKey, CaseIterable {
    case userEmail, accountType, oauthClientID, rootLabel, contactGroupLabel
    case relayIMessages, relaySMS, restrictToSelectedServices, filterMode
    case excludedHandles, excludedChatIdentifiers, includedHandles, includedChatIdentifiers
    case excludedKeywords, excludeOTPAndShortCodes, relayTapbacks, relayEditsAndUnsends
    case relayImages, relayOtherAttachments, maxAttachmentSizeMB
    case enableContactEnrichmentSync, enableTwoWayContactSync, updateExistingContactsOnly
    case bridgePhoneOnlyContactsWithAlias, dryRun
  }

  public init(from decoder: Decoder) throws {
    let fields = try decoder.container(keyedBy: CodingKeys.self)
    let policy = try fields.nestedContainer(keyedBy: PolicyKey.self, forKey: .config)
    for key in PolicyKey.allCases {
      guard policy.contains(key), try !policy.decodeNil(forKey: key) else {
        throw GoogleDestinationError.incompletePolicy
      }
    }
    id = try fields.decode(UUID.self, forKey: .id)
    name = try fields.decode(String.self, forKey: .name)
    isEnabled = try fields.decode(Bool.self, forKey: .isEnabled)
    reusePrimaryClient = try fields.decode(Bool.self, forKey: .reusePrimaryClient)
    sendVoicemail = try fields.decodeIfPresent(Bool.self, forKey: .sendVoicemail) ?? false
    hasVoicemail = try fields.decodeIfPresent(Bool.self, forKey: .hasVoicemail) ?? false
    config = try fields.decode(RelayConfig.self, forKey: .config)
    guard config.restrictToSelectedServices else { throw GoogleDestinationError.incompletePolicy }
  }
}

public enum GoogleDestinationError: Error, LocalizedError, Equatable {
  case unsupportedVersion, incompletePolicy, duplicateID, duplicateAccount
  case missingAccount, missingClient, missingSources, missingLabel, missingAllowlist, twoWaySync

  public var errorDescription: String? {
    switch self {
    case .unsupportedVersion: "Update Mac Relay to open these Google account settings."
    case .incompletePolicy:
      "The saved Google account settings are incomplete. Check the source selections."
    case .duplicateID: "Two Google destinations have the same identifier."
    case .duplicateAccount: "This Google account is already configured. Edit the existing account."
    case .missingAccount: "Enter the Google account email address."
    case .missingClient: "Choose an OAuth client for this Google account."
    case .missingSources: "Choose at least one source for this Google account."
    case .missingLabel: "Enter a label for each selected destination."
    case .missingAllowlist: "Choose at least one handle or chat to send to this account."
    case .twoWaySync: "Only the primary account can sync contact changes back to Apple Contacts."
    }
  }
}

public struct GoogleDestinationsStore: Sendable {
  public static var defaultURL: URL {
    RelayPaths.appSupportDirectory.appendingPathComponent("Google", isDirectory: true)
      .appendingPathComponent("destinations.json")
  }

  private struct Document: Codable {
    let version: Int
    let destinations: [GoogleDestination]
  }

  public let fileURL: URL
  private let primaryEmail: String?

  public init(fileURL: URL = GoogleDestinationsStore.defaultURL, primaryEmail: String? = nil) {
    self.fileURL = fileURL
    self.primaryEmail = primaryEmail
  }

  public func load() throws -> [GoogleDestination] {
    let data: Data
    do {
      data = try Data(contentsOf: fileURL)
    } catch CocoaError.fileReadNoSuchFile {
      return []
    }
    let document = try JSONDecoder().decode(Document.self, from: data)
    guard document.version == 1 else { throw GoogleDestinationError.unsupportedVersion }
    try Self.validate(document.destinations, primaryEmail: currentPrimaryEmail())
    return document.destinations
  }

  public func save(_ destinations: [GoogleDestination]) throws {
    try Self.validate(destinations, primaryEmail: currentPrimaryEmail())
    let directory = fileURL.deletingLastPathComponent()
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(Document(version: 1, destinations: destinations))
    try data.write(to: fileURL, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
  }

  private func currentPrimaryEmail() throws -> String {
    if let primaryEmail { return primaryEmail }
    guard fileURL == Self.defaultURL else { return "" }
    return try RelayConfigStore().load().userEmail
  }

  public static func validate(_ destinations: [GoogleDestination], primaryEmail: String) throws {
    var ids: Set<UUID> = []
    var emails: Set<String> = [mailboxKey(primaryEmail)]
    for destination in destinations {
      guard ids.insert(destination.id).inserted else { throw GoogleDestinationError.duplicateID }
      let config = destination.config
      let email = config.userEmail.trimmingCharacters(in: .whitespacesAndNewlines)
      if !email.isEmpty {
        guard emails.insert(mailboxKey(email)).inserted else {
          throw GoogleDestinationError.duplicateAccount
        }
      }
      // Secondary settings come from disk as well as the UI. Guard conversions
      // to nanoseconds in both delivery tasks before accepting a saved policy.
      guard config.restrictToSelectedServices,
        (0...Int(UInt64.max / 1_000_000_000)).contains(config.sameSenderBatchWindowSeconds),
        (5...Int(UInt64.max / 60_000_000_000)).contains(config.contactSyncIntervalMinutes)
      else { throw GoogleDestinationError.incompletePolicy }
      guard !config.enableTwoWayContactSync else { throw GoogleDestinationError.twoWaySync }
      guard destination.isEnabled else { continue }
      let parts = email.split(separator: "@", omittingEmptySubsequences: false)
      guard parts.count == 2, !parts.contains(""), !email.contains(where: \.isWhitespace) else {
        throw GoogleDestinationError.missingAccount
      }
      if destination.requiresGoogleOAuth {
        guard !config.oauthClientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
          throw GoogleDestinationError.missingClient
        }
      }
      guard destination.hasMessages || destination.hasContacts || destination.hasVoicemail else {
        throw GoogleDestinationError.missingSources
      }
      if destination.hasMessages && !validLabel(config.rootLabel)
        || destination.hasContacts && !validLabel(config.contactGroupLabel)
      {
        throw GoogleDestinationError.missingLabel
      }
      if destination.hasMessages && config.filterMode == .allowlist {
        let entries = config.includedHandles + config.includedChatIdentifiers
        guard
          entries.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        else {
          throw GoogleDestinationError.missingAllowlist
        }
      }
    }
  }

  private static func validLabel(_ text: String) -> Bool {
    !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && text.rangeOfCharacter(from: .controlCharacters) == nil
  }

  // Consumer Gmail addresses can reach the same mailbox via dots, plus tags
  // and either Google domain. Workspace addresses have domain-specific rules.
  public static func mailboxKey(_ address: String) -> String {
    let email = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let parts = email.split(separator: "@", omittingEmptySubsequences: false)
    guard parts.count == 2, parts[1] == "gmail.com" || parts[1] == "googlemail.com" else {
      return email
    }
    return parts[0].prefix(while: { $0 != "+" }).replacingOccurrences(of: ".", with: "")
      + "@gmail.com"
  }
}
