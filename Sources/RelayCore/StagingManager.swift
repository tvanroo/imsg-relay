import Foundation

public enum StagingError: Error, LocalizedError, Sendable, Equatable {
  case diskFull(availableBytes: Int64, requiredFloorBytes: Int64)
  case stagingQuotaExceeded(currentBytes: Int64, maxBytes: Int64)
  case writeFailed(String)

  public var errorDescription: String? {
    switch self {
    case .diskFull(let avail, let floor):
      return "Staging disk free space (\(avail) bytes) is below required floor (\(floor) bytes)."
    case .stagingQuotaExceeded(let current, let max):
      return "Staging directory usage (\(current) bytes) exceeds configured limit (\(max) bytes)."
    case .writeFailed(let detail):
      return "Staging write failed: \(detail)"
    }
  }
}

public struct StagingManager: Sendable {
  public let rootURL: URL
  public let minFreeBytes: Int64
  public let maxUsageBytes: Int64
  public let faultInjector: FaultInjector?
  private let freeBytesProvider: @Sendable (URL) throws -> Int64

  public init(
    rootURL: URL = RelayCorePaths.stagingDirectory,
    minFreeBytes: Int64 = 5 * 1024 * 1024 * 1024,
    maxUsageBytes: Int64 = 10 * 1024 * 1024 * 1024,
    faultInjector: FaultInjector? = nil,
    freeBytesProvider: (@Sendable (URL) throws -> Int64)? = nil
  ) {
    self.rootURL = rootURL
    self.minFreeBytes = max(1024 * 1024, minFreeBytes)
    self.maxUsageBytes = max(1024 * 1024, maxUsageBytes)
    self.faultInjector = faultInjector
    self.freeBytesProvider = freeBytesProvider ?? Self.defaultFreeBytesProvider
  }

  public static func defaultFreeBytesProvider(for url: URL) throws -> Int64 {
    let targetDir =
      FileManager.default.fileExists(atPath: url.path) ? url : url.deletingLastPathComponent()
    let values = try targetDir.resourceValues(forKeys: [
      .volumeAvailableCapacityForImportantUsageKey,
      .volumeAvailableCapacityKey,
    ])
    if let important = values.volumeAvailableCapacityForImportantUsage {
      return important
    }
    if let standard = values.volumeAvailableCapacity {
      return Int64(standard)
    }
    return 0
  }

  public func ensureRootExists() throws {
    try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
  }

  public func checkAvailableSpace(additionalBytesNeeded: Int64 = 0) async throws -> Int64 {
    try ensureRootExists()
    if let faultInjector, await faultInjector.simulateDiskFull {
      throw StagingError.diskFull(availableBytes: 0, requiredFloorBytes: minFreeBytes)
    }

    let available = try freeBytesProvider(rootURL)
    let required = minFreeBytes + max(0, additionalBytesNeeded)
    if available < required {
      throw StagingError.diskFull(availableBytes: available, requiredFloorBytes: required)
    }

    let used = currentStagingUsageBytes()
    if used + max(0, additionalBytesNeeded) > maxUsageBytes {
      throw StagingError.stagingQuotaExceeded(
        currentBytes: used + max(0, additionalBytesNeeded),
        maxBytes: maxUsageBytes
      )
    }
    return available
  }

  public func currentStagingUsageBytes() -> Int64 {
    let fm = FileManager.default
    guard
      let enumerator = fm.enumerator(
        at: rootURL,
        includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
        options: [.skipsHiddenFiles]
      )
    else {
      return 0
    }
    var total: Int64 = 0
    for case let fileURL as URL in enumerator {
      if let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
        values.isRegularFile == true,
        let size = values.fileSize
      {
        total += Int64(size)
      }
    }
    return total
  }

  public func prepareDirectory(intentID: String, estimatedBytes: Int64 = 0) async throws -> URL {
    _ = try await checkAvailableSpace(additionalBytesNeeded: estimatedBytes)
    let dir = rootURL.appendingPathComponent(intentID, isDirectory: true)
    let fm = FileManager.default
    if fm.fileExists(atPath: dir.path) {
      try fm.removeItem(at: dir)
    }
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  public func cleanupDirectory(intentID: String) {
    let dir = rootURL.appendingPathComponent(intentID, isDirectory: true)
    try? FileManager.default.removeItem(at: dir)
  }

  @discardableResult
  public func cleanupOrphans(keeping activeIntentIDs: Set<String> = []) -> Int {
    let fm = FileManager.default
    guard let children = try? fm.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: nil)
    else {
      return 0
    }
    var removed = 0
    for url in children where !activeIntentIDs.contains(url.lastPathComponent) {
      if (try? fm.removeItem(at: url)) != nil {
        removed += 1
      }
    }
    return removed
  }
}
