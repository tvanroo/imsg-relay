import CryptoKit
import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

public struct FileStatSnapshot: Equatable, Sendable {
  public let isSymlink: Bool
  public let isDirectory: Bool
  public let isRegularFile: Bool
  public let uid: UInt32
  public let mode: UInt16
  public let inode: UInt64

  public init(
    isSymlink: Bool,
    isDirectory: Bool,
    isRegularFile: Bool,
    uid: UInt32,
    mode: UInt16,
    inode: UInt64
  ) {
    self.isSymlink = isSymlink
    self.isDirectory = isDirectory
    self.isRegularFile = isRegularFile
    self.uid = uid
    self.mode = mode
    self.inode = inode
  }
}

public protocol FileMetadataInspecting: Sendable {
  func lstatItem(at path: String) throws -> FileStatSnapshot?
  func isWritable(at path: String) -> Bool
  func currentUID() -> UInt32
}

public struct POSIXFileMetadataInspector: FileMetadataInspecting {
  public init() {}

  public func lstatItem(at path: String) throws -> FileStatSnapshot? {
    var st = stat()
    if lstat(path, &st) != 0 {
      if errno == ENOENT {
        return nil
      }
      throw AtomicConfigWriterError.ioFailure(String(cString: strerror(errno)))
    }
    let fileType = st.st_mode & S_IFMT
    return FileStatSnapshot(
      isSymlink: fileType == S_IFLNK,
      isDirectory: fileType == S_IFDIR,
      isRegularFile: fileType == S_IFREG,
      uid: st.st_uid,
      mode: UInt16(st.st_mode & 0o777),
      inode: UInt64(st.st_ino)
    )
  }

  public func isWritable(at path: String) -> Bool {
    access(path, W_OK) == 0
  }

  public func currentUID() -> UInt32 {
    getuid()
  }
}

public enum AtomicConfigWriterError: Error, Equatable, Sendable, LocalizedError {
  case symlinkTarget(String)
  case symlinkParentComponent(String)
  case nonRegularTarget(String)
  case foreignOwnership(path: String, actualUID: UInt32, expectedUID: UInt32)
  case readOnlyTarget(String)
  case preimageMismatch
  case validationFailed(String)
  case ioFailure(String)

  public var errorDescription: String? {
    switch self {
    case .symlinkTarget(let path):
      return "Refusing to access symlink target at \(path)."
    case .symlinkParentComponent(let path):
      return "Refusing to traverse symlink parent directory at \(path)."
    case .nonRegularTarget(let path):
      return "Target path is not a regular file: \(path)."
    case .foreignOwnership(let path, let actualUID, let expectedUID):
      return "Refusing foreign-owned file at \(path) (uid \(actualUID) != \(expectedUID))."
    case .readOnlyTarget(let path):
      return "Target path or parent directory is read-only: \(path)."
    case .preimageMismatch:
      return "Configuration file changed concurrently before write; aborting without overwrite."
    case .validationFailed(let reason):
      return "Serialized configuration failed pre-rename validation: \(reason)"
    case .ioFailure(let message):
      return "I/O error: \(message)"
    }
  }
}

public struct LockedConfigReadResult: Equatable, Sendable {
  public let data: Data?
  public let sha256: Data?
  public let mode: UInt16?

  public init(data: Data?, sha256: Data?, mode: UInt16?) {
    self.data = data
    self.sha256 = sha256
    self.mode = mode
  }
}

public struct AtomicConfigWriter: Sendable {
  private let inspector: any FileMetadataInspecting
  private let allowForeignOwnership: Bool

  public init(
    inspector: any FileMetadataInspecting = POSIXFileMetadataInspector(),
    allowForeignOwnership: Bool = false
  ) {
    self.inspector = inspector
    self.allowForeignOwnership = allowForeignOwnership
  }

  public static func sha256(of data: Data) -> Data {
    Data(SHA256.hash(data: data))
  }

  public func readExisting(
    at targetURL: URL,
    boundaryRoot: URL? = nil
  ) throws -> LockedConfigReadResult {
    try validatePathSafety(
      targetURL: targetURL, boundaryRoot: boundaryRoot, checkWriteAccess: false)

    guard let stat = try inspector.lstatItem(at: targetURL.path) else {
      return LockedConfigReadResult(data: nil, sha256: nil, mode: nil)
    }
    guard stat.isRegularFile else {
      throw AtomicConfigWriterError.nonRegularTarget(targetURL.path)
    }

    let data = try readFileNoFollowLocked(at: targetURL.path)
    return LockedConfigReadResult(
      data: data,
      sha256: Self.sha256(of: data),
      mode: stat.mode
    )
  }

  public func writeAtomically(
    _ data: Data,
    to targetURL: URL,
    boundaryRoot: URL? = nil,
    expectedPreimageSHA256: Data?,
    defaultMode: UInt16 = 0o600,
    ownerOnly: Bool = false,
    validateTempFile: (URL) throws -> Void
  ) throws {
    let parentURL = targetURL.deletingLastPathComponent()
    try ensureSafeParentDirectory(parentURL, boundaryRoot: boundaryRoot)
    try validatePathSafety(targetURL: targetURL, boundaryRoot: boundaryRoot, checkWriteAccess: true)

    let dirFD = open(parentURL.path, O_RDONLY)
    if dirFD < 0 {
      throw AtomicConfigWriterError.ioFailure(
        "open parent dir failed: \(String(cString: strerror(errno)))")
    }
    defer { close(dirFD) }

    if flock(dirFD, LOCK_EX) != 0 {
      throw AtomicConfigWriterError.ioFailure(
        "flock parent dir failed: \(String(cString: strerror(errno)))")
    }
    defer { _ = flock(dirFD, LOCK_UN) }

    let currentStat = try inspector.lstatItem(at: targetURL.path)
    if let currentStat {
      try validateStat(currentStat, path: targetURL.path, expectDirectory: false)
    }

    let targetMode: UInt16
    if let currentStat {
      let existingData = try readFileNoFollowLocked(at: targetURL.path)
      let actualHash = Self.sha256(of: existingData)
      guard expectedPreimageSHA256 == actualHash else {
        throw AtomicConfigWriterError.preimageMismatch
      }
      targetMode = ownerOnly ? 0o600 : currentStat.mode
    } else {
      guard expectedPreimageSHA256 == nil else {
        throw AtomicConfigWriterError.preimageMismatch
      }
      targetMode = defaultMode
    }

    let tempName = ".\(targetURL.lastPathComponent).mac-relay.tmp.\(UUID().uuidString)"
    let tempURL = parentURL.appendingPathComponent(tempName)
    let tempFD = open(
      tempURL.path,
      O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW,
      mode_t(targetMode)
    )
    if tempFD < 0 {
      let err = errno
      if err == EACCES || err == EROFS || err == EPERM {
        throw AtomicConfigWriterError.readOnlyTarget(targetURL.path)
      }
      throw AtomicConfigWriterError.ioFailure(
        "create temp file failed: \(String(cString: strerror(err)))")
    }

    var renamed = false
    var tempClosed = false
    defer {
      if !tempClosed {
        _ = close(tempFD)
      }
      if !renamed {
        _ = unlink(tempURL.path)
      }
    }

    if fchmod(tempFD, mode_t(targetMode)) != 0 {
      throw AtomicConfigWriterError.ioFailure("fchmod failed: \(String(cString: strerror(errno)))")
    }
    try writeAll(data, to: tempFD)
    if fsync(tempFD) != 0 {
      throw AtomicConfigWriterError.ioFailure(
        "fsync temp file failed: \(String(cString: strerror(errno)))")
    }
    close(tempFD)
    tempClosed = true

    do {
      try validateTempFile(tempURL)
    } catch let error as AtomicConfigWriterError {
      throw error
    } catch {
      throw AtomicConfigWriterError.validationFailed(error.localizedDescription)
    }

    if rename(tempURL.path, targetURL.path) != 0 {
      let err = errno
      if err == EACCES || err == EROFS || err == EPERM {
        throw AtomicConfigWriterError.readOnlyTarget(targetURL.path)
      }
      throw AtomicConfigWriterError.ioFailure(
        "atomic rename failed: \(String(cString: strerror(err)))")
    }
    renamed = true
    _ = fsync(dirFD)
  }

  private func validatePathSafety(
    targetURL: URL,
    boundaryRoot: URL?,
    checkWriteAccess: Bool
  ) throws {
    let parentURL = targetURL.deletingLastPathComponent()
    try validateParentChain(parentURL: parentURL, boundaryRoot: boundaryRoot)

    if let targetStat = try inspector.lstatItem(at: targetURL.path) {
      try validateStat(targetStat, path: targetURL.path, expectDirectory: false)
      if checkWriteAccess && !inspector.isWritable(at: targetURL.path) {
        throw AtomicConfigWriterError.readOnlyTarget(targetURL.path)
      }
    }

    if checkWriteAccess, try inspector.lstatItem(at: parentURL.path) != nil {
      if !inspector.isWritable(at: parentURL.path) {
        throw AtomicConfigWriterError.readOnlyTarget(parentURL.path)
      }
    }
  }

  private func validateParentChain(parentURL: URL, boundaryRoot: URL?) throws {
    if let parentStat = try inspector.lstatItem(at: parentURL.path) {
      if parentStat.isSymlink {
        throw AtomicConfigWriterError.symlinkParentComponent(parentURL.path)
      }
      try validateOwnership(parentStat, path: parentURL.path)
    }

    guard let boundaryRoot else { return }
    let normalizedParent = parentURL.standardizedFileURL.path
    let normalizedRoot = boundaryRoot.standardizedFileURL.path
    guard normalizedParent.hasPrefix(normalizedRoot) else { return }

    var cursor = boundaryRoot.standardizedFileURL
    let relative = String(normalizedParent.dropFirst(normalizedRoot.count))
      .split(separator: "/")
      .map(String.init)
    for component in relative {
      cursor.appendPathComponent(component, isDirectory: true)
      if let stat = try inspector.lstatItem(at: cursor.path) {
        if stat.isSymlink {
          throw AtomicConfigWriterError.symlinkParentComponent(cursor.path)
        }
        try validateOwnership(stat, path: cursor.path)
      }
    }
  }

  private func ensureSafeParentDirectory(_ parentURL: URL, boundaryRoot: URL?) throws {
    try validateParentChain(parentURL: parentURL, boundaryRoot: boundaryRoot)
    if try inspector.lstatItem(at: parentURL.path) == nil {
      do {
        try FileManager.default.createDirectory(
          at: parentURL,
          withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700]
        )
      } catch {
        throw AtomicConfigWriterError.readOnlyTarget(parentURL.path)
      }
    }
  }

  private func validateStat(_ stat: FileStatSnapshot, path: String, expectDirectory: Bool) throws {
    if stat.isSymlink {
      throw AtomicConfigWriterError.symlinkTarget(path)
    }
    if expectDirectory && !stat.isDirectory {
      throw AtomicConfigWriterError.nonRegularTarget(path)
    }
    if !expectDirectory && !stat.isRegularFile {
      throw AtomicConfigWriterError.nonRegularTarget(path)
    }
    try validateOwnership(stat, path: path)
  }

  private func validateOwnership(_ stat: FileStatSnapshot, path: String) throws {
    guard !allowForeignOwnership else { return }
    let expected = inspector.currentUID()
    if stat.uid != expected {
      throw AtomicConfigWriterError.foreignOwnership(
        path: path,
        actualUID: stat.uid,
        expectedUID: expected
      )
    }
  }

  private func readFileNoFollowLocked(at path: String) throws -> Data {
    let fd = open(path, O_RDONLY | O_NOFOLLOW)
    if fd < 0 {
      let err = errno
      if err == ELOOP {
        throw AtomicConfigWriterError.symlinkTarget(path)
      }
      throw AtomicConfigWriterError.ioFailure(
        "open target failed: \(String(cString: strerror(err)))")
    }
    defer { close(fd) }

    if flock(fd, LOCK_SH) != 0 {
      throw AtomicConfigWriterError.ioFailure(
        "flock target failed: \(String(cString: strerror(errno)))")
    }
    defer { _ = flock(fd, LOCK_UN) }

    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    var data = Data()
    while true {
      let count = buffer.withUnsafeMutableBytes { raw -> Int in
        guard let base = raw.baseAddress else { return 0 }
        return read(fd, base, raw.count)
      }
      if count > 0 {
        data.append(buffer, count: count)
      } else if count == 0 {
        break
      } else if errno == EINTR {
        continue
      } else {
        throw AtomicConfigWriterError.ioFailure("read failed: \(String(cString: strerror(errno)))")
      }
    }
    return data
  }

  private func writeAll(_ data: Data, to fd: Int32) throws {
    try data.withUnsafeBytes { raw in
      guard let base = raw.baseAddress else { return }
      var offset = 0
      while offset < raw.count {
        let written = write(fd, base.advanced(by: offset), raw.count - offset)
        if written > 0 {
          offset += written
        } else if written < 0 && errno == EINTR {
          continue
        } else {
          let err = errno
          if err == EACCES || err == EROFS || err == EPERM {
            throw AtomicConfigWriterError.readOnlyTarget("temp file")
          }
          throw AtomicConfigWriterError.ioFailure("write failed: \(String(cString: strerror(err)))")
        }
      }
    }
  }
}
