import Darwin
import Foundation

/// A dedicated directory, never a shared preferences file. All store instances lock the
/// same directory across read-modify-replace so a stale writer cannot resurrect a grant.
struct AssistantMailDisk: Sendable {
  private let directory: URL
  private let filename = "mailbox.plist"
  private let byteLimit = 2 * 1024 * 1024

  init(_ directory: URL) throws {
    guard directory.isFileURL else { throw AssistantMailError.unavailable }
    self.directory = directory
    do {
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    } catch {
      throw AssistantMailError.unavailable
    }
  }

  private func validate(_ fd: Int32, directory: Bool) throws -> Int {
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_uid == geteuid(),
      info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
      info.st_mode & 0o077 == 0,
      directory || (info.st_nlink == 1 && info.st_size > 0 && info.st_size <= byteLimit)
    else { throw AssistantMailError.unavailable }
    return Int(info.st_size)
  }

  func transaction<Value: Codable, Result>(
    initial: Value, beforeCommit: () throws -> Void = {},
    _ change: (inout Value) throws -> (Result, Bool)
  ) throws -> Result {
    let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw AssistantMailError.unavailable }
    defer { close(fd) }
    _ = try validate(fd, directory: true)
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw AssistantMailError.unavailable }
    defer { flock(fd, LOCK_UN) }
    do {
      // Discard any uncommitted snapshot left by an interrupted writer.
      try clearPending(at: fd)
      var state = initial
      if let data = try readData(at: fd) {
        state = try PropertyListDecoder().decode(Value.self, from: data)
      }
      let (result, changed) = try change(&state)
      if changed {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try replace(encoder.encode(state), at: fd, beforeCommit: beforeCommit)
      } else {
        try beforeCommit()
      }
      return result
    } catch let error as AssistantMailError {
      throw error
    } catch {
      // Keep paths and decoder output away from callers and logs.
      throw AssistantMailError.unavailable
    }
  }

  private func readData(at directory: Int32) throws -> Data? {
    let fd = openat(directory, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    if fd < 0 {
      if errno == ENOENT { return nil }
      throw AssistantMailError.unavailable
    }
    defer { close(fd) }
    let length = try validate(fd, directory: false)
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    guard let data = try file.read(upToCount: length), data.count == length else {
      throw AssistantMailError.unavailable
    }
    return data
  }

  private func replace(_ data: Data, at directory: Int32, beforeCommit: () throws -> Void) throws {
    guard data.count <= byteLimit else { throw AssistantMailError.full }
    let name = ".mailbox.next"
    let fd = openat(directory, name, O_WRONLY | O_CLOEXEC | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw AssistantMailError.unavailable }
    defer {
      close(fd)
      _ = unlinkat(directory, name, 0)
    }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    try file.write(contentsOf: data)
    try file.synchronize()
    try beforeCommit()
    guard renameat(directory, name, directory, filename) == 0 else {
      throw AssistantMailError.unavailable
    }
  }

  private func clearPending(at directory: Int32) throws {
    guard unlinkat(directory, ".mailbox.next", 0) == 0 || errno == ENOENT else {
      throw AssistantMailError.unavailable
    }
  }
}
