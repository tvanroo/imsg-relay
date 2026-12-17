import Foundation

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

public struct AssistantLibraryState: Equatable, Sendable {
  fileprivate let selection: AssistantLibrarySelection?
  fileprivate let generation: UUID?
  // Include candidate libraries so confirming a switch cannot restore a stale target.
  fileprivate let libraries: [DestinationConfig]
}

extension DestinationConfig {
  /// Cosmetic and archive settings do not change which server an assistant can reach.
  public func isSameAssistantLibrary(as other: DestinationConfig?) -> Bool {
    guard let other, kind == .immich, other.kind == .immich, enabled, other.enabled,
      id == other.id, keychainAccount == other.keychainAccount,
      immichAllowSelfSignedTLS == other.immichAllowSelfSignedTLS
    else { return false }
    return immichEndpoints.map { ImmichDestination.normalizeServerURL($0.shareURL) }
      == other.immichEndpoints.map { ImmichDestination.normalizeServerURL($0.shareURL) }
  }
}

extension MultiRelayConfig {
  public var assistantLibraryState: AssistantLibraryState {
    AssistantLibraryState(
      selection: assistantLibrary, generation: assistantLibraryGeneration,
      libraries: destinations.filter { $0.kind == .immich })
  }

  public mutating func pinAssistantLibrary() {
    guard assistantLibrary == nil else { return }
    let generation = assistantLibraryGeneration
    assistantLibrary = assistantImmichDestination.map { .immich($0.id) } ?? .disabled
    // Reading pre-selection files repeatedly must not create a new grant per read.
    assistantLibraryGeneration = generation
  }

  /// Match the library resolved by the read-only Immich adapter.
  public var assistantImmichDestination: DestinationConfig? {
    guard !hasAmbiguousStorageIDs else { return nil }
    let libraries = destinations.filter {
      $0.kind == .immich && $0.enabled && !$0.immichEndpoints.isEmpty
    }
    switch assistantLibrary {
    case .disabled: return nil
    case .immich(let id): return libraries.first { $0.id == id }
    case nil:
      guard assistantLibraryGeneration == nil else { return nil }
      return libraries.first { $0.id == photos.primaryDestinationID } ?? libraries.first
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
      || secondaryIDs(for: source).contains(id)
  }

  public func activePrimary(for source: ArchiveSource) -> DestinationConfig? {
    guard let id = primaryID(for: source) else { return nil }
    guard routePolicy.permits(from: source.endpoint, to: .storage(id)) else { return nil }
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
    setSecondaryIDs(secondaryIDs(for: source).filter { $0 != id }, for: source)
    switch source {
    case .photos:
      photos.primaryDestinationID = id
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

extension MultiRelayConfig {
  public func secondaryIDs(for source: ArchiveSource) -> [String] {
    switch source {
    case .photos: photos.secondaryDestinationIDs
    case .notes: additionalSources.notesSecondaryDestinationIDs
    case .voiceMemos: additionalSources.voiceMemosSecondaryDestinationIDs
    case .contacts: additionalSources.contactsSnapshotSecondaryDestinationIDs
    }
  }

  private mutating func setSecondaryIDs(_ ids: [String], for source: ArchiveSource) {
    switch source {
    case .photos: photos.secondaryDestinationIDs = ids
    case .notes: additionalSources.notesSecondaryDestinationIDs = ids
    case .voiceMemos: additionalSources.voiceMemosSecondaryDestinationIDs = ids
    case .contacts: additionalSources.contactsSnapshotSecondaryDestinationIDs = ids
    }
  }

  /// Only explicitly selected endpoints may run. A blocked primary stays selected
  /// and independent copies can continue. Never substitute an unrelated connection.
  public func activeDestinations(for source: ArchiveSource) -> [DestinationConfig] {
    guard isEnabled(source), let primary = primaryID(for: source),
      destinations.contains(where: { $0.id == primary && source.accepts($0.kind) })
    else { return [] }
    var seen = Set<String>()
    return ([primary] + secondaryIDs(for: source)).compactMap { id in
      guard seen.insert(id).inserted,
        routePolicy.permits(from: source.endpoint, to: .storage(id))
      else { return nil }
      return destinations.first { $0.id == id && $0.enabled && source.accepts($0.kind) }
    }
  }

  /// An import has its own scope and always requires a manual start.
  public func activeImport(from id: String) -> DestinationConfig? {
    guard routePolicy.permits(from: .storage(id), to: .photos) else { return nil }
    return destinations.first { $0.id == id && $0.enabled && $0.hasImportScope }
  }

  public mutating func setRoute(_ include: Bool, from source: ArchiveSource, to id: String) {
    guard routes(source, to: id) != include else { return }
    if include {
      guard destinations.contains(where: { $0.id == id && source.accepts($0.kind) }) else { return }
    }
    pinAssistantLibrary()
    var others = secondaryIDs(for: source).filter { $0 != id }
    if include {
      if primaryID(for: source) == nil {
        selectPrimary(id, for: source)
        setArchiveEnabled(true, for: source)
      } else {
        others.append(id)
      }
    } else if primaryID(for: source) == id {
      selectPrimary(others.first, for: source)
      if !others.isEmpty { others.removeFirst() }
    }
    setSecondaryIDs(others, for: source)
  }

  /// Merge routing only. Reject a stale sheet if a connection was replaced or
  /// edited. A disabled destination is still a valid endpoint of a blocked route.
  public mutating func mergeArchiveRoutes(from draft: MultiRelayConfig) -> Bool {
    guard destinations.count == draft.destinations.count else { return false }
    var next = self
    for index in destinations.indices {
      if next.destinations[index].kind == .immich {
        next.destinations[index].copyImportScope(from: draft.destinations[index])
      }
      guard next.destinations[index] == draft.destinations[index] else { return false }
    }
    if photos.primaryDestinationID != draft.photos.primaryDestinationID {
      next.pinAssistantLibrary()
    }
    for source in ArchiveSource.allCases {
      let primary = draft.primaryID(for: source)
      let ids = draft.secondaryIDs(for: source)
      if primary != primaryID(for: source) || ids != secondaryIDs(for: source)
        || isEnabled(source) != draft.isEnabled(source)
      {
        guard !draft.isEnabled(source) || primary != nil else { return false }
        let all = [primary].compactMap { $0 } + ids
        guard Set(all).count == all.count,
          all.allSatisfy({ id in
            destinations.contains { $0.id == id && source.accepts($0.kind) }
          })
        else { return false }
        next.selectPrimary(primary, for: source)
        next.setSecondaryIDs(ids, for: source)
        next.setArchiveEnabled(draft.isEnabled(source), for: source)
      }
    }
    next.routePolicy = draft.routePolicy
    self = next
    return true
  }
}

extension MultiRelayConfig {
  /// Compare against the last saved settings. New routes do not implicitly
  /// opt into historical imports. Only previously selected live copies resume.
  public func needsPhotoCatchUp(after previous: MultiRelayConfig, manuallyPaused: Bool) -> Bool {
    !photoCatchUpIDs(after: previous, manuallyPaused: manuallyPaused).isEmpty
  }

  public func photoCatchUpIDs(after previous: MultiRelayConfig, manuallyPaused: Bool) -> Set<String>
  {
    guard !manuallyPaused, photos.liveWatchEnabled else { return [] }
    let old = Set(previous.activeDestinations(for: .photos).map(\.id))
    return Set(
      activeDestinations(for: .photos).filter { destination in
        previous.routes(.photos, to: destination.id)
          && (!old.contains(destination.id) || !previous.photos.liveWatchEnabled)
      }.map(\.id))
  }

  public var hasAmbiguousStorageIDs: Bool {
    destinations.contains { $0.id.isEmpty }
      || Set(destinations.map(\.id)).count != destinations.count
  }
}
