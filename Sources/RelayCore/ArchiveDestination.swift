import CryptoKit
import Foundation

public enum DestinationError: Error, LocalizedError, Sendable, Equatable {
  case offline(String)
  case unmountedStub(path: String, actualFilesystem: String)
  case wrongVolumeUUID(expected: String, actual: String?)
  case disconnectedMidCopy(String)
  case verificationFailed(String)
  case invalidConfiguration(String)
  case commandFailed(String)
  case httpError(Int, String)

  public var errorDescription: String? {
    switch self {
    case .offline(let detail):
      return "Destination offline: \(detail)"
    case .unmountedStub(let path, let fs):
      return
        "Refusing to write to unmounted local directory stub at \(path) (filesystem=\(fs)). Mount the SMB/network share first."
    case .wrongVolumeUUID(let expected, let actual):
      return "Mounted volume UUID (\(actual ?? "none")) does not match expected UUID (\(expected))."
    case .disconnectedMidCopy(let detail):
      return "Destination disconnected mid-copy: \(detail)"
    case .verificationFailed(let detail):
      return "Destination verification failed: \(detail)"
    case .invalidConfiguration(let detail):
      return "Destination configuration invalid: \(detail)"
    case .commandFailed(let detail):
      return "Destination command failed: \(detail)"
    case .httpError(let code, let detail):
      return "Destination HTTP \(code): \(detail)"
    }
  }
}

public protocol ArchiveDestination: Sendable {
  var id: String { get }
  var name: String { get }
  var kind: DestinationKind { get }

  func checkHealth() async throws -> DestinationHealth
  func ensureArchiveIdentity() async throws -> ArchiveIdentity
  func publishRevision(
    _ staged: StagedRevision,
    relativeAssetDir: String,
    intentID: String,
    journal: PublicationJournal?,
    faultInjector: FaultInjector?
  ) async throws -> PublishOutcome
  func readLatestPointer(relativeAssetDir: String) async throws -> LatestPointer?
  func verifyRevision(relativeAssetDir: String, revisionName: String) async throws
    -> RevisionVerificationResult
  func listAssetDirectories() async throws -> [String]
  func restoreRevision(relativeAssetDir: String, revisionName: String, to localDir: URL)
    async throws
  func cleanupTemp(relativeAssetDir: String, intentID: String) async
}

public enum DigestUtils {
  public static func sha256Hex(fileURL: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: fileURL)
    defer { try? handle.close() }
    var hasher = SHA256()
    while true {
      let chunk = try handle.read(upToCount: 1024 * 1024)
      guard let chunk, !chunk.isEmpty else { break }
      hasher.update(data: chunk)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
  }

  public static func sha256Hex(data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  public static func sha256Hex(string: String) -> String {
    sha256Hex(data: Data(string.utf8))
  }

  public static func sha1Data(fileURL: URL) throws -> Data {
    let handle = try FileHandle(forReadingFrom: fileURL)
    defer { try? handle.close() }
    var hasher = Insecure.SHA1()
    while true {
      let chunk = try handle.read(upToCount: 1024 * 1024)
      guard let chunk, !chunk.isEmpty else { break }
      hasher.update(data: chunk)
    }
    return Data(hasher.finalize())
  }

  public static func sha1Base64(fileURL: URL) throws -> String {
    try sha1Data(fileURL: fileURL).base64EncodedString()
  }

  public static func sha1Base64(data: Data) -> String {
    Data(Insecure.SHA1.hash(data: data)).base64EncodedString()
  }

  public static func sha1Hex(data: Data) -> String {
    Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
}
