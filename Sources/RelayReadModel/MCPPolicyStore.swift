import Foundation
import RelayCore

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

public struct MCPPolicySnapshot: Codable, Equatable, Sendable {
  public var policyVersion: Int
  public var local: Set<MCPSource>
  public var remote: Set<MCPSource>
  /// Cloud ceiling only. A connection also needs its own approved preview scope.
  public var photoPreviewAllowed: Bool
  var sharedLocalPreviews: Set<MCPSource> = []
  public var sourceVersions: [String: Int]
  public var gmailFallbackActive: Bool
  public var localContentSources: Set<MCPSource>
  public var remoteContentSources: Set<MCPSource>
  public var folderBookmarks: [String: Data] = [:]
  public var localAssistants: [String: MCPAssistantIdentity] = [:]
  var individualLocalReads: [MCPAssistantIdentity: MCPIndividualReadGrant]?
  var grants: [MCPAssistantIdentity: MCPAssistantGrant] = [:]

  public static let empty = MCPPolicySnapshot()

  public init(
    policyVersion: Int = 1,
    local: Set<MCPSource> = [],
    remote: Set<MCPSource> = [],
    photoPreviewAllowed: Bool = false,
    sourceVersions: [String: Int] = [:],
    gmailFallbackActive: Bool = false,
    localContentSources: Set<MCPSource> = [],
    remoteContentSources: Set<MCPSource> = []
  ) {
    self.policyVersion = max(1, policyVersion)
    self.local = local
    self.remote = remote.intersection(local)
    self.photoPreviewAllowed = photoPreviewAllowed
    self.sharedLocalPreviews = photoPreviewAllowed ? local.intersection(Self.imageSources) : []
    self.sourceVersions = sourceVersions
    self.gmailFallbackActive = gmailFallbackActive
    self.localContentSources = localContentSources.intersection(local).filter(\.isExpanded)
    self.remoteContentSources = remoteContentSources.intersection(self.localContentSources)
      .intersection(self.remote)
  }

  private enum CodingKeys: String, CodingKey {
    case policyVersion
    case local
    case remote
    case photoPreviewAllowed
    case previewAccess
    case sourceVersions
    case gmailFallbackActive
    case scopedAccess
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let version = try container.decode(Int.self, forKey: .policyVersion)
    guard version >= 1, version < Int(UInt32.max) else {
      throw DecodingError.dataCorruptedError(
        forKey: .policyVersion,
        in: container,
        debugDescription: "policyVersion must be >= 1"
      )
    }
    let decodedLocal = try container.decode([MCPSource].self, forKey: .local)
    let decodedRemote = try container.decode([MCPSource].self, forKey: .remote)
    let previewAllowed = try container.decode(Bool.self, forKey: .photoPreviewAllowed)
    let versions = try container.decode([String: Int].self, forKey: .sourceVersions)
    let gmailFallback =
      try container.decodeIfPresent(Bool.self, forKey: .gmailFallbackActive) ?? false

    self.policyVersion = version
    guard Set(decodedLocal).count == decodedLocal.count,
      Set(decodedRemote).count == decodedRemote.count,
      !decodedLocal.contains(where: \.isExpanded), Set(decodedRemote).isSubset(of: decodedLocal),
      versions.allSatisfy({
        MCPSource(rawValue: $0.key)?.isExpanded == false && $0.value >= 0
          && $0.value < Int(UInt32.max)
      })
    else { throw MCPErrorPayload.sourceDenied() }
    self.local = Set(decodedLocal)
    self.remote = Set(decodedRemote)
    self.photoPreviewAllowed = previewAllowed
    self.sourceVersions = versions
    self.gmailFallbackActive = gmailFallback
    self.localContentSources = []
    self.remoteContentSources = []
    let legacyPreviews = !container.contains(.previewAccess)
    if !legacyPreviews {
      try applyPreviewAccess(container.decode(MCPPreviewAccess.self, forKey: .previewAccess))
    } else if previewAllowed {
      sharedLocalPreviews = local.intersection(Self.imageSources)
    }
    if container.contains(.scopedAccess) {
      try apply(
        container.decode(MCPScopedPolicy.self, forKey: .scopedAccess),
        legacyPreviews: legacyPreviews)
    } else {
      try validateIndividualReads()
    }
  }

  // Older builds read only the original six. If they rewrite the policy, the private
  // extension disappears atomically. A later upgrade cannot resurrect those grants.
  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(policyVersion, forKey: .policyVersion)
    // A reader that ignores the newer section must not grant shared access.
    let projection = usesIndividualLocalAccess ? [] : MCPCatalogRevision.legacy.sources
    try c.encode(projection.filter(local.contains), forKey: .local)
    try c.encode(projection.filter(remote.contains), forKey: .remote)
    // An older build cannot represent independent preview approvals. Fail closed there.
    try c.encode(false, forKey: .photoPreviewAllowed)
    try c.encode(MCPPreviewAccess(self), forKey: .previewAccess)
    try c.encode(
      usesIndividualLocalAccess
        ? [:] : sourceVersions.filter { MCPSource(rawValue: $0.key)?.isExpanded == false },
      forKey: .sourceVersions)
    try c.encode(gmailFallbackActive, forKey: .gmailFallbackActive)
    let scoped = MCPScopedPolicy(self)
    if !scoped.isEmpty { try c.encode(scoped, forKey: .scopedAccess) }
  }

  public func isAllowed(source: MCPSource, for caller: MCPCallerKind) -> Bool {
    guard local.contains(source), caller.allows(source: source) else { return false }
    if source.isExpanded { return effectiveSelection(for: caller, source: source) != nil }
    if caller.isRemote {
      return remote.contains(source) && caller.allows(source: source)
    }
    return !usesIndividualLocalAccess || localReadSources(for: caller.identity).contains(source)
  }

  // A missing or unreadable file resets to version 1. A restored file can also
  // reuse a version. Compare effective permissions without depending on other grants.
  func preservesAccess(of previous: Self, for caller: MCPCallerKind) -> Bool {
    guard policyVersion == previous.policyVersion,
      readGeneration(for: caller) == previous.readGeneration(for: caller),
      generation(for: caller) == previous.generation(for: caller)
    else { return false }
    return caller.catalogRevision.sources.allSatisfy { source in
      if source.isExpanded {
        return effectiveSelection(for: caller, source: source)
          == previous.effectiveSelection(for: caller, source: source)
      }
      return isAllowed(source: source, for: caller)
        == previous.isAllowed(source: source, for: caller)
        && isPhotoPreviewAllowed(for: caller, source: source)
          == previous.isPhotoPreviewAllowed(for: caller, source: source)
    }
  }

  public func isPhotoPreviewAllowed(
    for caller: MCPCallerKind,
    source: MCPSource = .photos
  ) -> Bool {
    guard Self.imageSources.contains(source), isAllowed(source: source, for: caller) else {
      return false
    }
    if caller.isRemote { return photoPreviewAllowed && caller.allowsPreview }
    return localPreviewSources(for: caller.identity).contains(source)
  }
}

public protocol MCPPolicyProviding: Sendable {
  func snapshot() -> MCPPolicySnapshot

  /// Read the authoritative policy after the last asynchronous permission check.
  func freshSnapshot() -> MCPPolicySnapshot
}

extension MCPPolicyProviding {
  public func freshSnapshot() -> MCPPolicySnapshot { snapshot() }
}

public final class MCPPolicyStore: MCPPolicyProviding, @unchecked Sendable {
  public let fileURL: URL

  private let lock = NSLock()
  private let fallback: MCPPolicySnapshot
  private var current: MCPPolicySnapshot
  private var corruptOnLastLoad: Bool = false

  /// The app starts with separate permissions when no usable policy exists.
  /// A valid saved policy always wins, even if every shared source is off.
  public init(
    fileURL: URL = RelayCorePaths.mcpPolicyFile, individualAccessByDefault: Bool = false
  ) {
    self.fileURL = fileURL
    var fallback = MCPPolicySnapshot.empty
    if individualAccessByDefault { fallback.individualLocalReads = [:] }
    self.fallback = fallback
    let loaded = Self.loadFromDisk(fileURL: fileURL, fallback: fallback)
    self.current = loaded.snapshot
    self.corruptOnLastLoad = loaded.wasCorrupt
  }

  public var lastLoadWasCorrupt: Bool {
    lock.withLock { corruptOnLastLoad }
  }

  public func snapshot() -> MCPPolicySnapshot {
    lock.withLock { current }
  }

  // The app and standalone CLI may hold distinct stores for the same policy file.
  public func freshSnapshot() -> MCPPolicySnapshot { reload() }

  @discardableResult
  public func reload() -> MCPPolicySnapshot {
    lock.withLock {
      let loaded = Self.loadFromDisk(fileURL: fileURL, fallback: fallback)
      current = loaded.snapshot
      corruptOnLastLoad = loaded.wasCorrupt
      return current
    }
  }

  @discardableResult
  public func setLocalEnabled(_ source: MCPSource, enabled: Bool) throws -> MCPPolicySnapshot {
    try update { policy in
      if enabled {
        policy.local.insert(source)
      } else {
        policy.local.remove(source)
      }
    }
  }

  @discardableResult
  public func setLocalSources(_ sources: Set<MCPSource>) throws -> MCPPolicySnapshot {
    try update { policy in
      policy.local = sources
    }
  }

  @discardableResult
  public func setRemoteEnabled(_ source: MCPSource, enabled: Bool) throws -> MCPPolicySnapshot {
    try update { policy in
      if enabled {
        policy.remote.insert(source)
      } else {
        policy.remote.remove(source)
      }
    }
  }

  @discardableResult
  public func setRemoteSources(_ sources: Set<MCPSource>) throws -> MCPPolicySnapshot {
    try update { policy in
      policy.remote = sources
    }
  }

  /// Legacy combined setting. Shared readers receive previews only for currently
  /// enabled image sources. Individual grants are never updated by this setter.
  @discardableResult
  public func setPhotoPreviewAllowed(_ allowed: Bool) throws -> MCPPolicySnapshot {
    try update { policy in
      policy.setRemotePreviewAllowed(allowed)
      if !policy.usesIndividualLocalAccess {
        policy.sharedLocalPreviews =
          allowed ? policy.local.intersection(MCPPolicySnapshot.imageSources) : []
      }
    }
  }

  @discardableResult
  public func setGmailFallbackActive(_ active: Bool) throws -> MCPPolicySnapshot {
    try update { policy in
      policy.gmailFallbackActive = active
    }
  }

  @discardableResult
  public func update(_ mutate: (inout MCPPolicySnapshot) throws -> Void) throws -> MCPPolicySnapshot
  {
    try lock.withLock {
      try checkCurrent()
      let previous = current
      var next = previous
      try mutate(&next)

      // Enforce invariant: remote must remain a subset of local.
      next.remote = next.remote.intersection(next.local)

      next.narrowGrants(previous: previous)

      let changedLocal = previous.local.symmetricDifference(next.local)
      let changedRemote = previous.remote.symmetricDifference(next.remote)
      let previewChanged =
        previous.photoPreviewAllowed != next.photoPreviewAllowed
        || (!next.usesIndividualLocalAccess
          && previous.sharedLocalPreviews != next.sharedLocalPreviews)

      try next.validate()
      var touchedSources = changedLocal.union(changedRemote)
        .union(previous.localContentSources.symmetricDifference(next.localContentSources))
        .union(previous.remoteContentSources.symmetricDifference(next.remoteContentSources))
      if previewChanged {
        touchedSources.insert(.photos)
        touchedSources.insert(.immich)
      }

      if !touchedSources.isEmpty {
        guard previous.policyVersion < Int(UInt32.max) - 1 else {
          throw MCPErrorPayload.sourceDenied()
        }
        next.policyVersion = previous.policyVersion + 1
        for src in touchedSources {
          next.sourceVersions[src.rawValue, default: 0] += 1
        }
      }

      if next == previous && FileManager.default.fileExists(atPath: fileURL.path)
        && !corruptOnLastLoad
      {
        try checkCurrent()
        return current
      }

      try next.validate()
      try Self.writeAtomically(next, to: fileURL, verify: checkCurrent)
      current = next
      corruptOnLastLoad = false
      return next
    }
  }

  // Compare the whole policy. Individual revocations need not change the global version.
  private func checkCurrent() throws {
    let persisted = Self.loadFromDisk(fileURL: fileURL, fallback: fallback)
    guard persisted.snapshot == current, persisted.wasCorrupt == corruptOnLastLoad else {
      current = persisted.snapshot
      corruptOnLastLoad = persisted.wasCorrupt
      throw MCPErrorPayload.consentChanged()
    }
  }

  private static let maxPolicyBytes = 16 * 1024 * 1024

  private static func loadFromDisk(fileURL: URL, fallback: MCPPolicySnapshot)
    -> (snapshot: MCPPolicySnapshot, wasCorrupt: Bool)
  {
    guard FileManager.default.fileExists(atPath: fileURL.path) else {
      return (fallback, false)
    }
    do {
      let descriptor = open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
      guard descriptor >= 0 else { return (fallback, true) }
      let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
      defer { try? handle.close() }
      var info = stat()
      guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
        info.st_uid == geteuid(), info.st_nlink == 1, info.st_size > 0,
        info.st_size <= maxPolicyBytes,
        let data = try handle.read(upToCount: Int(info.st_size)), data.count == info.st_size
      else {
        return (fallback, true)
      }
      let decoded = try JSONDecoder().decode(MCPPolicySnapshot.self, from: data)
      if info.st_mode & 0o077 != 0 && !MCPScopedPolicy(decoded).isEmpty {
        return (fallback, true)
      }
      return (decoded, false)
    } catch {
      // Fail closed to empty policy on unreadable or corrupt sidecar JSON.
      return (fallback, true)
    }
  }

  private static func writeAtomically(
    _ snapshot: MCPPolicySnapshot, to fileURL: URL, verify: () throws -> Void
  ) throws {
    let dir = fileURL.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(snapshot)
    guard data.count <= maxPolicyBytes else { throw MCPErrorPayload.resultTooLarge() }

    let tempURL = dir.appendingPathComponent(
      ".\(fileURL.lastPathComponent).tmp.\(UUID().uuidString)")
    let tempPath = tempURL.path
    let mode: mode_t = S_IRUSR | S_IWUSR  // 0600

    let fd = open(tempPath, O_WRONLY | O_CREAT | O_EXCL, mode)
    guard fd >= 0 else {
      throw NSError(
        domain: NSPOSIXErrorDomain,
        code: Int(errno),
        userInfo: [
          NSLocalizedDescriptionKey:
            "Failed to open policy temp file: \(String(cString: strerror(errno)))"
        ]
      )
    }

    var shouldUnlink = true
    var fdOpen = true
    defer {
      if fdOpen { _ = close(fd) }
      if shouldUnlink { _ = unlink(tempPath) }
    }

    if fchmod(fd, mode) != 0 {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }

    try data.withUnsafeBytes { rawBuffer in
      guard let baseAddress = rawBuffer.baseAddress else { return }
      var totalWritten = 0
      while totalWritten < rawBuffer.count {
        let remaining = rawBuffer.count - totalWritten
        let written = write(fd, baseAddress.advanced(by: totalWritten), remaining)
        if written < 0 {
          if errno == EINTR { continue }
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        totalWritten += written
      }
    }

    if fsync(fd) != 0 {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    if close(fd) != 0 {
      fdOpen = false
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    fdOpen = false

    // Atomic rename changes the policy inode. Use an empty lock file per policy
    // so unrelated settings in the same directory never delay or reject a save.
    let lockURL = dir.appendingPathComponent(".\(fileURL.lastPathComponent).lock")
    let writer = open(lockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, mode)
    guard writer >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    defer { _ = close(writer) }
    var info = stat()
    guard fstat(writer, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
      info.st_nlink == 1, info.st_size == 0, info.st_mode & 0o077 == 0
    else { throw MCPErrorPayload.consentChanged() }
    // A paused writer must never freeze the settings window. Retry from a fresh snapshot.
    guard flock(writer, LOCK_EX | LOCK_NB) == 0 else {
      if errno == EWOULDBLOCK { throw MCPErrorPayload.consentChanged() }
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    defer { _ = flock(writer, LOCK_UN) }
    // A second writer may have opened the old lock just before it was unlinked.
    // Only a lock still bound to this path can authorize a commit.
    var bound = stat()
    guard lstat(lockURL.path, &bound) == 0, bound.st_ino == info.st_ino,
      bound.st_dev == info.st_dev
    else { throw MCPErrorPayload.consentChanged() }
    defer { _ = unlink(lockURL.path) }
    try verify()
    if rename(tempPath, fileURL.path) != 0 {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    shouldUnlink = false
    _ = chmod(fileURL.path, mode)
  }
}
