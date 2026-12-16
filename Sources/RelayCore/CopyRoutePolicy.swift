/// Saved-copy permissions never grant access to an assistant, select a source
/// for an account, or turn on an export. They can only restrict a configured route.
public enum CopyEndpoint: Hashable, Codable, Sendable, Identifiable {
  case messages, voicemail, contacts, photos, notes, voiceMemos
  case google(String)
  case storage(String)

  public var id: Self { self }

  public var archiveSource: ArchiveSource? {
    switch self {
    case .photos: .photos
    case .notes: .notes
    case .voiceMemos: .voiceMemos
    case .contacts: .contacts
    default: nil
    }
  }
}

public struct CopyRoute: Hashable, Codable, Sendable, Identifiable {
  public let from: CopyEndpoint
  public let to: CopyEndpoint
  public var id: Self { self }

  public init(from: CopyEndpoint, to: CopyEndpoint) {
    self.from = from
    self.to = to
  }

  public var action: CopyAction? {
    switch (from, to) {
    case (.photos, .storage): .photoBackup
    case (.storage, .photos): .manualImport
    case (.notes, .storage), (.voiceMemos, .storage), (.contacts, .storage): .fileBackup
    case (.messages, .google): .messageArchive
    case (.voicemail, .google): .voicemailArchive
    case (.contacts, .google), (.google("primary"), .contacts): .contactSync
    default: nil
    }
  }
}

public enum CopyAction: Sendable {
  case photoBackup, manualImport, fileBackup, messageArchive, voicemailArchive, contactSync
}

public enum CopyBlocker: Hashable, Sendable {
  case incompatible, readDisabled, writeDisabled, sourceRefusal, destinationRefusal, paused
}

public enum PreferredLibrary: String, Codable, Sendable {
  case applePhotos, immich
}

public struct CopyRoutePolicy: Codable, Sendable, Equatable {
  public var readDisabled: Set<CopyEndpoint> = []
  public var writeDisabled: Set<CopyEndpoint> = []
  public var sourceRefusals: Set<CopyRoute> = []
  public var destinationRefusals: Set<CopyRoute> = []
  public var paused: Set<CopyRoute> = []
  public var preferredLibraries: [String: PreferredLibrary] = [:]

  public init() {}

  public func preferredLibrary(for id: String) -> PreferredLibrary {
    preferredLibraries[id] ?? .immich
  }

  public func permits(from: CopyEndpoint, to: CopyEndpoint) -> Bool {
    blockers(for: CopyRoute(from: from, to: to)).isEmpty
  }

  public func blockers(for route: CopyRoute) -> [CopyBlocker] {
    var result: [CopyBlocker] = []
    if route.action == nil { result.append(.incompatible) }
    if readDisabled.contains(route.from) { result.append(.readDisabled) }
    if writeDisabled.contains(route.to) { result.append(.writeDisabled) }
    if sourceRefusals.contains(route) { result.append(.sourceRefusal) }
    if destinationRefusals.contains(route) { result.append(.destinationRefusal) }
    if paused.contains(route) { result.append(.paused) }
    return result
  }
}

extension ArchiveSource {
  public var endpoint: CopyEndpoint {
    switch self {
    case .photos: .photos
    case .notes: .notes
    case .voiceMemos: .voiceMemos
    case .contacts: .contacts
    }
  }
}

extension DestinationConfig {
  public var hasImportScope: Bool {
    kind == .immich
      && (immichTwoWayImportNewAssets || immichTwoWayFavorites
        || immichTwoWayAlbums || immichTwoWayDatesAndLocations)
  }

  mutating func copyImportScope(from other: DestinationConfig) {
    immichTwoWayImportNewAssets = other.immichTwoWayImportNewAssets
    immichTwoWayFavorites = other.immichTwoWayFavorites
    immichTwoWayAlbums = other.immichTwoWayAlbums
    immichTwoWayDatesAndLocations = other.immichTwoWayDatesAndLocations
  }
}
