import Foundation

public enum GmailTransportMode: String, Codable, Sendable, CaseIterable {
  case gmailAPI
  case imapAppPassword

  public var displayName: String {
    switch self {
    case .gmailAPI: return "Google OAuth (Gmail API)"
    case .imapAppPassword: return "IMAP + App Password (No Google Cloud setup)"
    }
  }
}

public enum GoogleAccountType: String, Codable, Sendable, CaseIterable {
  case workspace
  case personal

  public var displayName: String {
    switch self {
    case .workspace: return "Google Workspace (Internal)"
    case .personal: return "Personal Gmail"
    }
  }
}

public enum RelayFilterMode: String, Codable, Sendable, CaseIterable {
  case denylist
  case allowlist

  public var displayName: String {
    switch self {
    case .denylist: return "Denylist (exclude listed)"
    case .allowlist: return "Allowlist (only listed)"
    }
  }
}

public struct RelayConfig: Codable, Sendable, Equatable {
  // MARK: - Account & OAuth
  public var userEmail: String
  public var myDisplayName: String
  public var myHandles: [String]
  public var oauthClientID: String
  public var accountType: GoogleAccountType
  public var gmailTransport: GmailTransportMode
  public var imapHost: String
  public var imapPort: Int

  // Older configurations relayed every service present in Messages.
  public var relayIMessages: Bool
  public var relaySMS: Bool
  // Older additional accounts selected only iMessage and/or SMS. Keep
  // those selections on upgrade until the owner opts into whole texts.
  public private(set) var includesAllTexts = false
  public var hasLimitedTextSelection: Bool {
    hasMessageSource
      && !(relayIMessages && relaySMS && (!restrictToSelectedServices || includesAllTexts))
  }

  public mutating func setMessagesEnabled(_ enabled: Bool) {
    relayIMessages = enabled
    relaySMS = enabled
    includesAllTexts = enabled
  }

  public var restrictToSelectedServices: Bool

  var hasMessageSource: Bool { relayIMessages || relaySMS }
  var hasScopedServices: Bool { restrictToSelectedServices || !relayIMessages || !relaySMS }

  // MARK: - Gmail & Threading
  public var rootLabel: String
  public static let defaultVoicemailLabel = "Voicemail"
  public var voicemailLabel = RelayConfig.defaultVoicemailLabel
  public var addServiceSublabels: Bool
  public var skipInbox: Bool
  public var markAsRead: Bool
  public var sameSenderBatchWindowSeconds: Int
  public var threadRolloverLimit: Int
  public var rolloverRecapMessageCount: Int

  // MARK: - Filters & Exclusions
  public var filterMode: RelayFilterMode
  public var excludedHandles: [String]
  public var excludedChatIdentifiers: [String]
  public var includedHandles: [String]
  public var includedChatIdentifiers: [String]
  public var excludedKeywords: [String]
  public var excludeOTPAndShortCodes: Bool
  public var relayTapbacks: Bool
  public var relayEditsAndUnsends: Bool

  // MARK: - Attachments
  public var relayImages: Bool
  public var convertHeicToJpeg: Bool
  public var relayOtherAttachments: Bool
  public var maxAttachmentSizeMB: Int

  // MARK: - Contacts Sync
  public var enableContactEnrichmentSync: Bool
  public var enableTwoWayContactSync: Bool
  public var updateExistingContactsOnly: Bool
  public var bridgePhoneOnlyContactsWithAlias: Bool
  public var contactGroupLabel: String
  public var contactSyncIntervalMinutes: Int

  // MARK: - Operations
  public var dryRun: Bool
  public var launchAtLogin: Bool
  public var defaultRegion: String
  public var messagesDBPath: String?

  public init(
    userEmail: String = "",
    myDisplayName: String = "",
    myHandles: [String] = [],
    oauthClientID: String = "",
    accountType: GoogleAccountType = .workspace,
    gmailTransport: GmailTransportMode = .gmailAPI,
    imapHost: String = IMAPGmailClient.defaultGmailHost,
    imapPort: Int = IMAPGmailClient.defaultIMAPPort,
    relayIMessages: Bool = true,
    relaySMS: Bool = true,
    restrictToSelectedServices: Bool = false,
    rootLabel: String = "iMessage",
    addServiceSublabels: Bool = true,
    skipInbox: Bool = true,
    markAsRead: Bool = true,
    sameSenderBatchWindowSeconds: Int = 60,
    threadRolloverLimit: Int = 90,
    rolloverRecapMessageCount: Int = 10,
    filterMode: RelayFilterMode = .denylist,
    excludedHandles: [String] = [],
    excludedChatIdentifiers: [String] = [],
    includedHandles: [String] = [],
    includedChatIdentifiers: [String] = [],
    excludedKeywords: [String] = [],
    excludeOTPAndShortCodes: Bool = true,
    relayTapbacks: Bool = true,
    relayEditsAndUnsends: Bool = true,
    relayImages: Bool = true,
    convertHeicToJpeg: Bool = true,
    relayOtherAttachments: Bool = true,
    maxAttachmentSizeMB: Int = 15,
    enableContactEnrichmentSync: Bool = true,
    enableTwoWayContactSync: Bool = false,
    updateExistingContactsOnly: Bool = false,
    bridgePhoneOnlyContactsWithAlias: Bool = true,
    contactGroupLabel: String = "iMessage Relay",
    contactSyncIntervalMinutes: Int = 60,
    dryRun: Bool = false,
    launchAtLogin: Bool = false,
    defaultRegion: String = "US",
    messagesDBPath: String? = nil
  ) {
    self.userEmail = userEmail
    self.myDisplayName = myDisplayName
    self.myHandles = myHandles
    self.oauthClientID = oauthClientID
    self.accountType = accountType
    self.gmailTransport = gmailTransport
    self.imapHost = imapHost
    self.imapPort = imapPort
    self.relayIMessages = relayIMessages
    self.relaySMS = relaySMS
    self.restrictToSelectedServices = restrictToSelectedServices
    self.rootLabel = rootLabel
    self.addServiceSublabels = addServiceSublabels
    self.skipInbox = skipInbox
    self.markAsRead = markAsRead
    self.sameSenderBatchWindowSeconds = max(0, sameSenderBatchWindowSeconds)
    self.threadRolloverLimit = min(max(10, threadRolloverLimit), 98)
    self.rolloverRecapMessageCount = min(max(1, rolloverRecapMessageCount), 25)
    self.filterMode = filterMode
    self.excludedHandles = excludedHandles
    self.excludedChatIdentifiers = excludedChatIdentifiers
    self.includedHandles = includedHandles
    self.includedChatIdentifiers = includedChatIdentifiers
    self.excludedKeywords = excludedKeywords
    self.excludeOTPAndShortCodes = excludeOTPAndShortCodes
    self.relayTapbacks = relayTapbacks
    self.relayEditsAndUnsends = relayEditsAndUnsends
    self.relayImages = relayImages
    self.convertHeicToJpeg = convertHeicToJpeg
    self.relayOtherAttachments = relayOtherAttachments
    self.maxAttachmentSizeMB = min(max(1, maxAttachmentSizeMB), 24)
    self.enableContactEnrichmentSync = enableContactEnrichmentSync
    self.enableTwoWayContactSync = enableTwoWayContactSync
    self.updateExistingContactsOnly = updateExistingContactsOnly
    self.bridgePhoneOnlyContactsWithAlias = bridgePhoneOnlyContactsWithAlias
    self.contactGroupLabel = contactGroupLabel
    self.contactSyncIntervalMinutes = max(5, contactSyncIntervalMinutes)
    self.dryRun = dryRun
    self.launchAtLogin = launchAtLogin
    self.defaultRegion = defaultRegion
    self.messagesDBPath = messagesDBPath
  }

  public var maxAttachmentBytes: Int64 {
    Int64(min(max(1, maxAttachmentSizeMB), 24)) * 1024 * 1024
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let defaults = RelayConfig()
    self.userEmail = try c.decodeIfPresent(String.self, forKey: .userEmail) ?? defaults.userEmail
    self.myDisplayName =
      try c.decodeIfPresent(String.self, forKey: .myDisplayName) ?? defaults.myDisplayName
    self.myHandles = try c.decodeIfPresent([String].self, forKey: .myHandles) ?? defaults.myHandles
    self.oauthClientID =
      try c.decodeIfPresent(String.self, forKey: .oauthClientID) ?? defaults.oauthClientID
    self.accountType =
      try c.decodeIfPresent(GoogleAccountType.self, forKey: .accountType) ?? defaults.accountType
    self.gmailTransport =
      try c.decodeIfPresent(GmailTransportMode.self, forKey: .gmailTransport)
      ?? defaults.gmailTransport
    self.imapHost = try c.decodeIfPresent(String.self, forKey: .imapHost) ?? defaults.imapHost
    self.imapPort = try c.decodeIfPresent(Int.self, forKey: .imapPort) ?? defaults.imapPort
    self.relayIMessages =
      try c.decodeIfPresent(Bool.self, forKey: .relayIMessages) ?? defaults.relayIMessages
    self.relaySMS = try c.decodeIfPresent(Bool.self, forKey: .relaySMS) ?? defaults.relaySMS
    self.includesAllTexts = try c.decodeIfPresent(Bool.self, forKey: .includesAllTexts) ?? false
    self.restrictToSelectedServices =
      try c.decodeIfPresent(Bool.self, forKey: .restrictToSelectedServices)
      ?? defaults.restrictToSelectedServices
    self.voicemailLabel =
      try c.decodeIfPresent(String.self, forKey: .voicemailLabel)
      ?? Self.defaultVoicemailLabel
    self.rootLabel = try c.decodeIfPresent(String.self, forKey: .rootLabel) ?? defaults.rootLabel
    self.addServiceSublabels =
      try c.decodeIfPresent(Bool.self, forKey: .addServiceSublabels) ?? defaults.addServiceSublabels
    self.skipInbox = try c.decodeIfPresent(Bool.self, forKey: .skipInbox) ?? defaults.skipInbox
    self.markAsRead = try c.decodeIfPresent(Bool.self, forKey: .markAsRead) ?? defaults.markAsRead
    self.sameSenderBatchWindowSeconds =
      try c.decodeIfPresent(Int.self, forKey: .sameSenderBatchWindowSeconds)
      ?? defaults.sameSenderBatchWindowSeconds
    self.threadRolloverLimit =
      try c.decodeIfPresent(Int.self, forKey: .threadRolloverLimit) ?? defaults.threadRolloverLimit
    self.rolloverRecapMessageCount =
      try c.decodeIfPresent(Int.self, forKey: .rolloverRecapMessageCount)
      ?? defaults.rolloverRecapMessageCount
    self.filterMode =
      try c.decodeIfPresent(RelayFilterMode.self, forKey: .filterMode) ?? defaults.filterMode
    self.excludedHandles =
      try c.decodeIfPresent([String].self, forKey: .excludedHandles) ?? defaults.excludedHandles
    self.excludedChatIdentifiers =
      try c.decodeIfPresent([String].self, forKey: .excludedChatIdentifiers)
      ?? defaults.excludedChatIdentifiers
    self.includedHandles =
      try c.decodeIfPresent([String].self, forKey: .includedHandles) ?? defaults.includedHandles
    self.includedChatIdentifiers =
      try c.decodeIfPresent([String].self, forKey: .includedChatIdentifiers)
      ?? defaults.includedChatIdentifiers
    self.excludedKeywords =
      try c.decodeIfPresent([String].self, forKey: .excludedKeywords) ?? defaults.excludedKeywords
    self.excludeOTPAndShortCodes =
      try c.decodeIfPresent(Bool.self, forKey: .excludeOTPAndShortCodes)
      ?? defaults.excludeOTPAndShortCodes
    self.relayTapbacks =
      try c.decodeIfPresent(Bool.self, forKey: .relayTapbacks) ?? defaults.relayTapbacks
    self.relayEditsAndUnsends =
      try c.decodeIfPresent(Bool.self, forKey: .relayEditsAndUnsends)
      ?? defaults.relayEditsAndUnsends
    self.relayImages =
      try c.decodeIfPresent(Bool.self, forKey: .relayImages) ?? defaults.relayImages
    self.convertHeicToJpeg =
      try c.decodeIfPresent(Bool.self, forKey: .convertHeicToJpeg) ?? defaults.convertHeicToJpeg
    self.relayOtherAttachments =
      try c.decodeIfPresent(Bool.self, forKey: .relayOtherAttachments)
      ?? defaults.relayOtherAttachments
    self.maxAttachmentSizeMB =
      try c.decodeIfPresent(Int.self, forKey: .maxAttachmentSizeMB) ?? defaults.maxAttachmentSizeMB
    self.enableContactEnrichmentSync =
      try c.decodeIfPresent(Bool.self, forKey: .enableContactEnrichmentSync)
      ?? defaults.enableContactEnrichmentSync
    self.enableTwoWayContactSync =
      try c.decodeIfPresent(Bool.self, forKey: .enableTwoWayContactSync)
      ?? defaults.enableTwoWayContactSync
    self.updateExistingContactsOnly =
      try c.decodeIfPresent(Bool.self, forKey: .updateExistingContactsOnly)
      ?? defaults.updateExistingContactsOnly
    self.bridgePhoneOnlyContactsWithAlias =
      try c.decodeIfPresent(Bool.self, forKey: .bridgePhoneOnlyContactsWithAlias)
      ?? defaults.bridgePhoneOnlyContactsWithAlias
    self.contactGroupLabel =
      try c.decodeIfPresent(String.self, forKey: .contactGroupLabel) ?? defaults.contactGroupLabel
    self.contactSyncIntervalMinutes =
      try c.decodeIfPresent(Int.self, forKey: .contactSyncIntervalMinutes)
      ?? defaults.contactSyncIntervalMinutes
    self.dryRun = try c.decodeIfPresent(Bool.self, forKey: .dryRun) ?? defaults.dryRun
    self.launchAtLogin =
      try c.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? defaults.launchAtLogin
    self.defaultRegion =
      try c.decodeIfPresent(String.self, forKey: .defaultRegion) ?? defaults.defaultRegion
    self.messagesDBPath = try c.decodeIfPresent(String.self, forKey: .messagesDBPath)
  }
}

public enum RelayPaths {
  public static var configDirectory: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(".config", isDirectory: true)
      .appendingPathComponent("imsg-relay", isDirectory: true)
  }

  public static var configFile: URL {
    configDirectory.appendingPathComponent("config.json")
  }

  public static var appSupportDirectory: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library", isDirectory: true)
      .appendingPathComponent("Application Support", isDirectory: true)
      .appendingPathComponent("imsg-relay", isDirectory: true)
  }

  public static var stateDatabase: URL {
    appSupportDirectory.appendingPathComponent("state.sqlite")
  }

  public static var logsDirectory: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library", isDirectory: true)
      .appendingPathComponent("Logs", isDirectory: true)
      .appendingPathComponent("imsg-relay", isDirectory: true)
  }

  public static var launchAgentPlist: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library", isDirectory: true)
      .appendingPathComponent("LaunchAgents", isDirectory: true)
      .appendingPathComponent("com.imsg-relay.agent.plist")
  }
}

public struct RelayConfigStore: Sendable {
  public let fileURL: URL

  public init(fileURL: URL = RelayPaths.configFile) {
    self.fileURL = fileURL
  }

  public func load() throws -> RelayConfig {
    guard FileManager.default.fileExists(atPath: fileURL.path) else {
      return RelayConfig()
    }
    let data = try Data(contentsOf: fileURL)
    let decoder = JSONDecoder()
    return try decoder.decode(RelayConfig.self, from: data)
  }

  public func save(_ config: RelayConfig) throws {
    let dir = fileURL.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(config)
    try data.write(to: fileURL, options: .atomic)
  }
}
