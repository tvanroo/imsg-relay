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
  public var photoPreviewAllowed: Bool
  public var sourceVersions: [String: Int]
  public var gmailFallbackActive: Bool

  public static let empty = MCPPolicySnapshot()

  public init(
    policyVersion: Int = 1,
    local: Set<MCPSource> = [],
    remote: Set<MCPSource> = [],
    photoPreviewAllowed: Bool = false,
    sourceVersions: [String: Int] = [:],
    gmailFallbackActive: Bool = false
  ) {
    self.policyVersion = max(1, policyVersion)
    self.local = local
    self.remote = remote.intersection(local)
    self.photoPreviewAllowed = photoPreviewAllowed
    self.sourceVersions = sourceVersions
    self.gmailFallbackActive = gmailFallbackActive
  }

  private enum CodingKeys: String, CodingKey {
    case policyVersion
    case local
    case remote
    case photoPreviewAllowed
    case sourceVersions
    case gmailFallbackActive
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let version = try container.decode(Int.self, forKey: .policyVersion)
    guard version >= 1 else {
      throw DecodingError.dataCorruptedError(
        forKey: .policyVersion,
        in: container,
        debugDescription: "policyVersion must be >= 1"
      )
    }
    let decodedLocal = try container.decode(Set<MCPSource>.self, forKey: .local)
    let decodedRemote = try container.decode(Set<MCPSource>.self, forKey: .remote)
    let previewAllowed = try container.decode(Bool.self, forKey: .photoPreviewAllowed)
    let versions = try container.decode([String: Int].self, forKey: .sourceVersions)
    let gmailFallback =
      try container.decodeIfPresent(Bool.self, forKey: .gmailFallbackActive) ?? false

    self.policyVersion = version
    self.local = decodedLocal
    self.remote = decodedRemote.intersection(decodedLocal)
    self.photoPreviewAllowed = previewAllowed
    self.sourceVersions = versions
    self.gmailFallbackActive = gmailFallback
  }

  public func isAllowed(source: MCPSource, for caller: MCPCallerKind) -> Bool {
    guard local.contains(source) else { return false }
    if caller.isRemote {
      return remote.contains(source) && caller.allows(source: source)
    }
    return true
  }

  public func isPhotoPreviewAllowed(
    for caller: MCPCallerKind,
    source: MCPSource = .photos
  ) -> Bool {
    guard isAllowed(source: source, for: caller), photoPreviewAllowed else {
      return false
    }
    return caller.allowsPreview
  }
}

public protocol MCPPolicyProviding: Sendable {
  func snapshot() -> MCPPolicySnapshot
}

public final class MCPPolicyStore: MCPPolicyProviding, @unchecked Sendable {
  public let fileURL: URL

  private let lock = NSLock()
  private var current: MCPPolicySnapshot
  private var corruptOnLastLoad: Bool = false

  public init(fileURL: URL = RelayCorePaths.mcpPolicyFile) {
    self.fileURL = fileURL
    let loaded = Self.loadFromDisk(fileURL: fileURL)
    self.current = loaded.snapshot
    self.corruptOnLastLoad = loaded.wasCorrupt
  }

  public var lastLoadWasCorrupt: Bool {
    lock.withLock { corruptOnLastLoad }
  }

  public func snapshot() -> MCPPolicySnapshot {
    lock.withLock { current }
  }

  @discardableResult
  public func reload() -> MCPPolicySnapshot {
    lock.withLock {
      let loaded = Self.loadFromDisk(fileURL: fileURL)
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

  @discardableResult
  public func setPhotoPreviewAllowed(_ allowed: Bool) throws -> MCPPolicySnapshot {
    try update { policy in
      policy.photoPreviewAllowed = allowed
    }
  }

  @discardableResult
  public func setGmailFallbackActive(_ active: Bool) throws -> MCPPolicySnapshot {
    try update { policy in
      policy.gmailFallbackActive = active
    }
  }

  @discardableResult
  public func update(_ mutate: (inout MCPPolicySnapshot) -> Void) throws -> MCPPolicySnapshot {
    try lock.withLock {
      let previous = current
      var next = previous
      mutate(&next)

      // Enforce invariant: remote must remain a subset of local.
      next.remote = next.remote.intersection(next.local)

      let changedLocal = previous.local.symmetricDifference(next.local)
      let changedRemote = previous.remote.symmetricDifference(next.remote)
      let previewChanged = previous.photoPreviewAllowed != next.photoPreviewAllowed

      var touchedSources = changedLocal.union(changedRemote)
      if previewChanged {
        touchedSources.insert(.photos)
        touchedSources.insert(.immich)
      }

      if !touchedSources.isEmpty {
        next.policyVersion = max(1, previous.policyVersion + 1)
        for src in touchedSources {
          next.sourceVersions[src.rawValue, default: 0] += 1
        }
      }

      if next == previous && FileManager.default.fileExists(atPath: fileURL.path)
        && !corruptOnLastLoad
      {
        return current
      }

      try Self.writeAtomically(next, to: fileURL)
      current = next
      corruptOnLastLoad = false
      return next
    }
  }

  private static func loadFromDisk(fileURL: URL) -> (snapshot: MCPPolicySnapshot, wasCorrupt: Bool)
  {
    guard FileManager.default.fileExists(atPath: fileURL.path) else {
      return (.empty, false)
    }
    do {
      let data = try Data(contentsOf: fileURL)
      guard !data.isEmpty else {
        return (.empty, true)
      }
      let decoded = try JSONDecoder().decode(MCPPolicySnapshot.self, from: data)
      return (decoded, false)
    } catch {
      // Fail closed to empty policy on unreadable or corrupt sidecar JSON.
      return (.empty, true)
    }
  }

  private static func writeAtomically(_ snapshot: MCPPolicySnapshot, to fileURL: URL) throws {
    let dir = fileURL.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(snapshot)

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

    if rename(tempPath, fileURL.path) != 0 {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    shouldUnlink = false
    _ = chmod(fileURL.path, mode)
  }
}
