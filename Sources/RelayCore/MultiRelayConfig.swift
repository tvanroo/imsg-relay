import Foundation

public struct PhotosPipelineConfig: Codable, Sendable, Equatable {
  public var enabled: Bool
  public var libraryPath: String
  public var photosDatabasePath: String?
  public var pilotAlbumName: String
  public var excludedAlbumNames: [String]
  public var excludeHidden: Bool
  public var excludeTrashed: Bool
  public var allowNetworkDownloadForCloudOriginals: Bool
  public var batchSize: Int
  public var maxConcurrentExports: Int
  public var primaryDestinationID: String?
  public var secondaryDestinationIDs: [String]
  public var stagingMinFreeGB: Double
  public var stagingMaxUsageGB: Double
  public var offNASMaxStaleHours: Int
  public var liveWatchEnabled: Bool

  public init(
    enabled: Bool = false,
    libraryPath: String = "",
    photosDatabasePath: String? = nil,
    pilotAlbumName: String = "",
    excludedAlbumNames: [String] = [],
    excludeHidden: Bool = true,
    excludeTrashed: Bool = true,
    allowNetworkDownloadForCloudOriginals: Bool = false,
    batchSize: Int = 50,
    maxConcurrentExports: Int = 2,
    primaryDestinationID: String? = nil,
    secondaryDestinationIDs: [String] = [],
    stagingMinFreeGB: Double = 5.0,
    stagingMaxUsageGB: Double = 10.0,
    offNASMaxStaleHours: Int = 48,
    liveWatchEnabled: Bool = true
  ) {
    self.enabled = enabled
    self.libraryPath = libraryPath.isEmpty ? Self.defaultPhotosLibraryPath : libraryPath
    self.photosDatabasePath = photosDatabasePath
    self.pilotAlbumName = pilotAlbumName
    self.excludedAlbumNames = excludedAlbumNames
    self.excludeHidden = excludeHidden
    self.excludeTrashed = excludeTrashed
    self.allowNetworkDownloadForCloudOriginals = allowNetworkDownloadForCloudOriginals
    self.batchSize = max(1, min(batchSize, 500))
    self.maxConcurrentExports = max(1, min(maxConcurrentExports, 8))
    self.primaryDestinationID = primaryDestinationID
    self.secondaryDestinationIDs = secondaryDestinationIDs
    self.stagingMinFreeGB = max(0.5, stagingMinFreeGB)
    self.stagingMaxUsageGB = max(1.0, stagingMaxUsageGB)
    self.offNASMaxStaleHours = max(1, offNASMaxStaleHours)
    self.liveWatchEnabled = liveWatchEnabled
  }

  public static var defaultPhotosLibraryPath: String {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Pictures", isDirectory: true)
      .appendingPathComponent("Photos Library.photoslibrary", isDirectory: true)
      .path
  }

  public var resolvedPhotosDatabasePath: String {
    if let explicit = photosDatabasePath, !explicit.isEmpty {
      return explicit
    }
    return URL(fileURLWithPath: libraryPath, isDirectory: true)
      .appendingPathComponent("database", isDirectory: true)
      .appendingPathComponent("Photos.sqlite")
      .path
  }
}

public struct AdditionalSourcesConfig: Codable, Sendable, Equatable {
  public var voiceMemosEnabled: Bool
  public var voiceMemosSourcePath: String
  public var voiceMemosDestinationID: String?
  public var voiceMemosSecondaryDestinationIDs: [String]

  public var notesEnabled: Bool
  public var notesDatabasePath: String
  public var notesDestinationID: String?
  public var notesSecondaryDestinationIDs: [String]

  public var contactsSnapshotEnabled: Bool
  public var contactsSnapshotDestinationID: String?
  public var contactsSnapshotSecondaryDestinationIDs: [String]
  public var contactsSnapshotIntervalHours: Int

  public init(
    voiceMemosEnabled: Bool = false,
    voiceMemosSourcePath: String = "",
    voiceMemosDestinationID: String? = nil,
    voiceMemosSecondaryDestinationIDs: [String] = [],
    notesEnabled: Bool = false,
    notesDatabasePath: String = "",
    notesDestinationID: String? = nil,
    notesSecondaryDestinationIDs: [String] = [],
    contactsSnapshotEnabled: Bool = false,
    contactsSnapshotDestinationID: String? = nil,
    contactsSnapshotSecondaryDestinationIDs: [String] = [],
    contactsSnapshotIntervalHours: Int = 24
  ) {
    self.voiceMemosEnabled = voiceMemosEnabled
    self.voiceMemosSourcePath =
      voiceMemosSourcePath.isEmpty ? Self.defaultVoiceMemosPath : voiceMemosSourcePath
    self.voiceMemosDestinationID = voiceMemosDestinationID
    self.voiceMemosSecondaryDestinationIDs = voiceMemosSecondaryDestinationIDs
    self.notesEnabled = notesEnabled
    self.notesDatabasePath =
      notesDatabasePath.isEmpty ? Self.defaultNotesDatabasePath : notesDatabasePath
    self.notesDestinationID = notesDestinationID
    self.notesSecondaryDestinationIDs = notesSecondaryDestinationIDs
    self.contactsSnapshotEnabled = contactsSnapshotEnabled
    self.contactsSnapshotDestinationID = contactsSnapshotDestinationID
    self.contactsSnapshotSecondaryDestinationIDs = contactsSnapshotSecondaryDestinationIDs
    self.contactsSnapshotIntervalHours = max(1, contactsSnapshotIntervalHours)
  }

  public static var defaultVoiceMemosPath: String {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library", isDirectory: true)
      .appendingPathComponent("Group Containers", isDirectory: true)
      .appendingPathComponent("group.com.apple.VoiceMemos.shared", isDirectory: true)
      .appendingPathComponent("Recordings", isDirectory: true)
      .path
  }

  public static var defaultNotesDatabasePath: String {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library", isDirectory: true)
      .appendingPathComponent("Group Containers", isDirectory: true)
      .appendingPathComponent("group.com.apple.notes", isDirectory: true)
      .appendingPathComponent("NoteStore.sqlite")
      .path
  }
}

public struct RelayThrottleConfig: Codable, Sendable, Equatable {
  /// 0 = unlimited
  public var maxItemsPerMinute: Int
  /// 0 = unlimited
  public var maxUploadMBPerSecond: Double
  /// 0 = none
  public var batchCooldownSeconds: Double
  public var maxConcurrentUploads: Int
  public var pauseOnBatteryPower: Bool
  public var pauseInLowPowerMode: Bool
  public var quietHoursEnabled: Bool
  public var quietHoursStartHour: Int
  public var quietHoursEndHour: Int
  public var maxRetryAttempts: Int
  public var retryBaseDelaySeconds: Double

  public init(
    maxItemsPerMinute: Int = 0,
    maxUploadMBPerSecond: Double = 0,
    batchCooldownSeconds: Double = 0,
    maxConcurrentUploads: Int = 2,
    pauseOnBatteryPower: Bool = false,
    pauseInLowPowerMode: Bool = false,
    quietHoursEnabled: Bool = false,
    quietHoursStartHour: Int = 22,
    quietHoursEndHour: Int = 7,
    maxRetryAttempts: Int = 5,
    retryBaseDelaySeconds: Double = 2.0
  ) {
    self.maxItemsPerMinute = max(0, maxItemsPerMinute)
    self.maxUploadMBPerSecond = max(0, maxUploadMBPerSecond)
    self.batchCooldownSeconds = max(0, batchCooldownSeconds)
    self.maxConcurrentUploads = max(1, min(maxConcurrentUploads, 8))
    self.pauseOnBatteryPower = pauseOnBatteryPower
    self.pauseInLowPowerMode = pauseInLowPowerMode
    self.quietHoursEnabled = quietHoursEnabled
    self.quietHoursStartHour = max(0, min(quietHoursStartHour, 23))
    self.quietHoursEndHour = max(0, min(quietHoursEndHour, 23))
    self.maxRetryAttempts = max(1, min(maxRetryAttempts, 20))
    self.retryBaseDelaySeconds = max(0.25, retryBaseDelaySeconds)
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      maxItemsPerMinute: try c.decodeIfPresent(Int.self, forKey: .maxItemsPerMinute) ?? 0,
      maxUploadMBPerSecond: try c.decodeIfPresent(Double.self, forKey: .maxUploadMBPerSecond) ?? 0,
      batchCooldownSeconds: try c.decodeIfPresent(Double.self, forKey: .batchCooldownSeconds) ?? 0,
      maxConcurrentUploads: try c.decodeIfPresent(Int.self, forKey: .maxConcurrentUploads) ?? 2,
      pauseOnBatteryPower: try c.decodeIfPresent(Bool.self, forKey: .pauseOnBatteryPower) ?? false,
      pauseInLowPowerMode: try c.decodeIfPresent(Bool.self, forKey: .pauseInLowPowerMode) ?? false,
      quietHoursEnabled: try c.decodeIfPresent(Bool.self, forKey: .quietHoursEnabled) ?? false,
      quietHoursStartHour: try c.decodeIfPresent(Int.self, forKey: .quietHoursStartHour) ?? 22,
      quietHoursEndHour: try c.decodeIfPresent(Int.self, forKey: .quietHoursEndHour) ?? 7,
      maxRetryAttempts: try c.decodeIfPresent(Int.self, forKey: .maxRetryAttempts) ?? 5,
      retryBaseDelaySeconds: try c.decodeIfPresent(Double.self, forKey: .retryBaseDelaySeconds)
        ?? 2.0
    )
  }
}

public struct MultiRelayConfig: Codable, Sendable, Equatable {
  public var schemaVersion: Int
  public var messagesGmailEnabled: Bool
  public var legacyConfigPath: String
  public var legacyStateDatabasePath: String
  public var legacyMigratedAt: Date?
  public var photos: PhotosPipelineConfig
  public var destinations: [DestinationConfig] {
    didSet {
      guard case .immich(let id) = assistantLibrary else { return }
      let previous = oldValue.first { $0.id == id }
      if previous?.isSameAssistantLibrary(as: assistantImmichDestination) != true {
        assistantLibrary = .disabled
      }
    }
  }
  /// Only files predating library selection may use the legacy default.
  public var assistantLibrary: AssistantLibrarySelection? {
    didSet {
      if assistantLibrary != oldValue { assistantLibraryGeneration = UUID() }
    }
  }
  /// Unchanged legacy grants have a stable nil generation until the first transition.
  public internal(set) var assistantLibraryGeneration: UUID?
  public var routePolicy = CopyRoutePolicy()
  public var additionalSources: AdditionalSourcesConfig
  public var throttle: RelayThrottleConfig

  public init(
    schemaVersion: Int = 2,
    messagesGmailEnabled: Bool = true,
    legacyConfigPath: String = RelayCorePaths.legacyConfigFile.path,
    legacyStateDatabasePath: String = RelayCorePaths.legacyStateDatabase.path,
    legacyMigratedAt: Date? = nil,
    photos: PhotosPipelineConfig = PhotosPipelineConfig(),
    destinations: [DestinationConfig] = [],
    additionalSources: AdditionalSourcesConfig = AdditionalSourcesConfig(),
    throttle: RelayThrottleConfig = RelayThrottleConfig()
  ) {
    self.schemaVersion = schemaVersion
    self.messagesGmailEnabled = messagesGmailEnabled
    self.legacyConfigPath = legacyConfigPath
    self.legacyStateDatabasePath = legacyStateDatabasePath
    self.legacyMigratedAt = legacyMigratedAt
    self.photos = photos
    self.destinations = destinations
    self.additionalSources = additionalSources
    self.throttle = throttle
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 2
    self.messagesGmailEnabled =
      try c.decodeIfPresent(Bool.self, forKey: .messagesGmailEnabled) ?? true
    self.legacyConfigPath =
      try c.decodeIfPresent(String.self, forKey: .legacyConfigPath)
      ?? RelayCorePaths.legacyConfigFile.path
    self.legacyStateDatabasePath =
      try c.decodeIfPresent(String.self, forKey: .legacyStateDatabasePath)
      ?? RelayCorePaths.legacyStateDatabase.path
    self.legacyMigratedAt = try c.decodeIfPresent(Date.self, forKey: .legacyMigratedAt)
    self.photos =
      try c.decodeIfPresent(PhotosPipelineConfig.self, forKey: .photos) ?? PhotosPipelineConfig()
    self.destinations =
      try c.decodeIfPresent([DestinationConfig].self, forKey: .destinations) ?? []
    if c.contains(.routePolicy) {
      self.routePolicy = try c.decode(CopyRoutePolicy.self, forKey: .routePolicy)
    } else if photos.enabled && photos.primaryDestinationID == nil {
      // Prior versions implicitly chose the first enabled destination. Resolve it
      // only while decoding legacy files, before any storage reorder or edit.
      let legacyID = destinations.first(where: \.enabled)?.id
      photos.primaryDestinationID = legacyID
      photos.secondaryDestinationIDs.removeAll { $0 == legacyID }
    }
    self.assistantLibrary = try c.decodeIfPresent(
      AssistantLibrarySelection.self, forKey: .assistantLibrary)
    self.assistantLibraryGeneration = try c.decodeIfPresent(
      UUID.self, forKey: .assistantLibraryGeneration)
    if assistantLibrary == nil
      && (c.contains(.assistantLibrary) || c.contains(.assistantLibraryGeneration))
    {
      self.assistantLibrary = .disabled
    }
    self.additionalSources =
      try c.decodeIfPresent(AdditionalSourcesConfig.self, forKey: .additionalSources)
      ?? AdditionalSourcesConfig()
    self.throttle =
      try c.decodeIfPresent(RelayThrottleConfig.self, forKey: .throttle) ?? RelayThrottleConfig()
    pinAssistantLibrary()
  }
}

public struct LegacyMigrationReport: Sendable, Equatable {
  public let configMigrated: Bool
  public let legacyConfigDetected: Bool
  public let legacyStateDBDetected: Bool
  public let legacyConfigBackupPath: String?
}

public struct MultiRelayConfigStore: Sendable {
  public let fileURL: URL
  public let legacyConfigURL: URL
  public let legacyStateDBURL: URL

  public init(
    fileURL: URL = RelayCorePaths.configFile,
    legacyConfigURL: URL = RelayCorePaths.legacyConfigFile,
    legacyStateDBURL: URL = RelayCorePaths.legacyStateDatabase
  ) {
    self.fileURL = fileURL
    self.legacyConfigURL = legacyConfigURL
    self.legacyStateDBURL = legacyStateDBURL
  }

  public func load() throws -> MultiRelayConfig {
    let fm = FileManager.default
    if fm.fileExists(atPath: fileURL.path) {
      let data = try Data(contentsOf: fileURL)
      let decoder = JSONDecoder()
      decoder.dateDecodingStrategy = .iso8601
      return try decoder.decode(MultiRelayConfig.self, from: data)
    }

    var initial = MultiRelayConfig(
      legacyConfigPath: legacyConfigURL.path,
      legacyStateDatabasePath: legacyStateDBURL.path
    )
    if fm.fileExists(atPath: legacyConfigURL.path) || fm.fileExists(atPath: legacyStateDBURL.path) {
      initial.legacyMigratedAt = Date()
      initial.messagesGmailEnabled = true
    }
    return initial
  }

  /// Reject a stale window before an unrelated settings edit can restore sharing.
  private func verifyAssistantLibrary(_ expected: AssistantLibraryState) throws {
    var current = try load()
    current.pinAssistantLibrary()
    guard current.assistantLibraryState == expected else {
      throw DestinationError.invalidConfiguration(
        "Immich access changed. Reopen Mac Relay to review this connection.")
    }
  }

  /// Persist revocation before the caller touches Keychain. A later credential or
  /// destination save failure must leave the library unshared.
  public func prepareForCredentialChange(
    account: String, in config: MultiRelayConfig, checking expected: AssistantLibraryState
  ) throws -> MultiRelayConfig? {
    guard config.assistantLibraryState == expected else {
      throw DestinationError.invalidConfiguration("Review the changed connection before saving.")
    }
    try verifyAssistantLibrary(expected)
    guard config.assistantImmichDestination?.keychainAccount == account else { return nil }
    var stopped = config
    stopped.assistantLibrary = .disabled
    try save(stopped)
    return stopped
  }

  public func save(_ config: MultiRelayConfig, checking expected: AssistantLibraryState) throws {
    try verifyAssistantLibrary(expected)
    try save(config)
  }

  public func save(_ config: MultiRelayConfig) throws {
    let dir = fileURL.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    let data = try encoder.encode(config)
    try data.write(to: fileURL, options: .atomic)
  }

  /// Non-destructively detects legacy `imsg-relay` installation and writes
  /// `mac-relay/config.json` linking to the live legacy Messages state DB & config
  /// without mutating or deleting the legacy files.
  @discardableResult
  public func migrateFromLegacyIfNeeded() throws -> LegacyMigrationReport {
    let fm = FileManager.default
    let legacyConfigExists = fm.fileExists(atPath: legacyConfigURL.path)
    let legacyDBExists = fm.fileExists(atPath: legacyStateDBURL.path)

    if fm.fileExists(atPath: fileURL.path) {
      return LegacyMigrationReport(
        configMigrated: false,
        legacyConfigDetected: legacyConfigExists,
        legacyStateDBDetected: legacyDBExists,
        legacyConfigBackupPath: legacyConfigExists ? legacyConfigURL.path : nil
      )
    }

    var config = MultiRelayConfig(
      legacyConfigPath: legacyConfigURL.path,
      legacyStateDatabasePath: legacyStateDBURL.path,
      legacyMigratedAt: (legacyConfigExists || legacyDBExists) ? Date() : nil
    )
    config.messagesGmailEnabled = true

    if legacyConfigExists || legacyDBExists {
      try save(config)
      return LegacyMigrationReport(
        configMigrated: true,
        legacyConfigDetected: legacyConfigExists,
        legacyStateDBDetected: legacyDBExists,
        legacyConfigBackupPath: legacyConfigExists ? legacyConfigURL.path : nil
      )
    }

    return LegacyMigrationReport(
      configMigrated: false,
      legacyConfigDetected: false,
      legacyStateDBDetected: false,
      legacyConfigBackupPath: nil
    )
  }
}
