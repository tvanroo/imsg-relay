public enum ArchiveSource: String, CaseIterable, Sendable {
  case photos = "Apple Photos"
  case notes = "Notes"
  case voiceMemos = "Voice Memos"
  case contacts = "Contacts snapshot"

  public func accepts(_ destination: DestinationKind) -> Bool {
    switch destination {
    case .immich: self == .photos
    case .localVolume, .smbNAS, .s3Compatible, .restic: true
    }
  }
}

public enum AssistantLibrarySelection: Codable, Equatable, Sendable {
  case disabled
  case immich(String)
}

extension MultiRelayConfig {
  public mutating func pinAssistantLibrary() {
    guard assistantLibrary == nil else { return }
    assistantLibrary = assistantImmichDestination.map { .immich($0.id) } ?? .disabled
  }

  /// Match the library resolved by the read-only Immich adapter.
  public var assistantImmichDestination: DestinationConfig? {
    let libraries = destinations.filter {
      $0.kind == .immich && $0.enabled && !$0.immichEndpoints.isEmpty
    }
    switch assistantLibrary {
    case .disabled: return nil
    case .immich(let id): return libraries.first { $0.id == id }
    case nil: return libraries.first { $0.id == photos.primaryDestinationID } ?? libraries.first
    }
  }

  public func primaryID(for source: ArchiveSource) -> String? {
    switch source {
    case .photos: photos.primaryDestinationID
    case .notes: additionalSources.notesDestinationID
    case .voiceMemos: additionalSources.voiceMemosDestinationID
    case .contacts: additionalSources.contactsSnapshotDestinationID
    }
  }

  public func isEnabled(_ source: ArchiveSource) -> Bool {
    switch source {
    case .photos: photos.enabled
    case .notes: additionalSources.notesEnabled
    case .voiceMemos: additionalSources.voiceMemosEnabled
    case .contacts: additionalSources.contactsSnapshotEnabled
    }
  }

  public func routes(_ source: ArchiveSource, to id: String) -> Bool {
    primaryID(for: source) == id
      || (source == .photos && photos.secondaryDestinationIDs.contains(id))
  }

  public func activePrimary(for source: ArchiveSource) -> DestinationConfig? {
    guard let id = primaryID(for: source) else { return nil }
    return destinations.first { $0.id == id && $0.enabled && source.accepts($0.kind) }
  }

  public mutating func setArchiveEnabled(_ enabled: Bool, for source: ArchiveSource) {
    switch source {
    case .photos: photos.enabled = enabled
    case .notes: additionalSources.notesEnabled = enabled
    case .voiceMemos: additionalSources.voiceMemosEnabled = enabled
    case .contacts: additionalSources.contactsSnapshotEnabled = enabled
    }
  }

  public mutating func selectPrimary(_ id: String?, for source: ArchiveSource) {
    if let id {
      guard destinations.contains(where: { $0.id == id && source.accepts($0.kind) }) else { return }
    } else {
      setArchiveEnabled(false, for: source)
    }
    switch source {
    case .photos:
      photos.primaryDestinationID = id
      photos.secondaryDestinationIDs.removeAll { $0 == id }
    case .notes: additionalSources.notesDestinationID = id
    case .voiceMemos: additionalSources.voiceMemosDestinationID = id
    case .contacts: additionalSources.contactsSnapshotDestinationID = id
    }
  }

  public mutating func removeStorage(_ id: String) {
    pinAssistantLibrary()
    if assistantLibrary == .immich(id) { assistantLibrary = .disabled }
    for source in ArchiveSource.allCases where primaryID(for: source) == id {
      selectPrimary(nil, for: source)
    }
    photos.secondaryDestinationIDs.removeAll { $0 == id }
    additionalSources.notesSecondaryDestinationIDs.removeAll { $0 == id }
    additionalSources.voiceMemosSecondaryDestinationIDs.removeAll { $0 == id }
    additionalSources.contactsSnapshotSecondaryDestinationIDs.removeAll { $0 == id }
    destinations.removeAll { $0.id == id }
  }
}
