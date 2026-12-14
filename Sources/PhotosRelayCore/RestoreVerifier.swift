import Foundation
import RelayCore

public struct RestoredAssetVerification: Codable, Sendable, Equatable {
  public let relativeAssetDir: String
  public let revisionName: String
  public let verifiedFiles: [String]
  public let xmpAssetIdentifier: String?
  public let xmpCaption: String?
  public let xmpDateCreatedISO: String?
  public let passed: Bool
  public let failureReason: String?
}

public struct RestoreVerificationReport: Codable, Sendable, Equatable {
  public let sourceLabel: String
  public let sourceRootPath: String
  public let sampledAssetCount: Int
  public let passedCount: Int
  public let failedCount: Int
  public let assets: [RestoredAssetVerification]

  public var allPassed: Bool {
    sampledAssetCount > 0 && failedCount == 0
  }
}

public struct DualRestoreVerificationReport: Codable, Sendable, Equatable {
  public let snapshotReport: RestoreVerificationReport?
  public let independentCopyReport: RestoreVerificationReport?

  public init(
    snapshotReport: RestoreVerificationReport? = nil,
    independentCopyReport: RestoreVerificationReport? = nil
  ) {
    self.snapshotReport = snapshotReport
    self.independentCopyReport = independentCopyReport
  }

  public var allPassed: Bool {
    let snapOK = snapshotReport?.allPassed ?? true
    let copyOK = independentCopyReport?.allPassed ?? true
    let hasAtLeastOne = (snapshotReport != nil) || (independentCopyReport != nil)
    return hasAtLeastOne && snapOK && copyOK
  }
}

public struct RestoreVerifier: Sendable {
  public init() {}

  /// Verifies sample assets by restoring the latest immutable revision from a filesystem
  /// snapshot or independent copy directory into a clean temporary directory, checking
  /// every component's SHA-256 against `manifest.json` and parsing `metadata.xmp`.
  public func verifyFilesystemSample(
    from sourceRoot: URL,
    label: String,
    sampleCount: Int = 5,
    restoreParentDir: URL = FileManager.default.temporaryDirectory
  ) async throws -> RestoreVerificationReport {
    let dest = AtomicFilesystemDestination(
      id: "restore-\(label)",
      name: label,
      rootURL: sourceRoot,
      requireNetworkFilesystem: false
    )
    let dirs = try await dest.listAssetDirectories()
    let selected = Array(dirs.prefix(max(1, sampleCount)))
    return try await verifyDestinationSample(
      destination: dest,
      relativeDirs: selected,
      label: label,
      sourceRootPath: sourceRoot.path,
      restoreParentDir: restoreParentDir
    )
  }

  public func verifyDestinationSample(
    destination: any ArchiveDestination,
    relativeDirs: [String],
    label: String,
    sourceRootPath: String,
    restoreParentDir: URL = FileManager.default.temporaryDirectory
  ) async throws -> RestoreVerificationReport {
    let restoreSession = restoreParentDir.appendingPathComponent(
      "mac-relay-restore-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: restoreSession, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: restoreSession) }

    var results: [RestoredAssetVerification] = []
    var passed = 0
    var failed = 0

    for relDir in relativeDirs {
      let assetRestoreDir = restoreSession.appendingPathComponent(
        relDir.replacingOccurrences(of: "/", with: "_"), isDirectory: true)
      do {
        guard let latest = try await destination.readLatestPointer(relativeAssetDir: relDir) else {
          failed += 1
          results.append(
            RestoredAssetVerification(
              relativeAssetDir: relDir,
              revisionName: "missing",
              verifiedFiles: [],
              xmpAssetIdentifier: nil,
              xmpCaption: nil,
              xmpDateCreatedISO: nil,
              passed: false,
              failureReason: "Missing latest.json"
            ))
          continue
        }

        try await destination.restoreRevision(
          relativeAssetDir: relDir,
          revisionName: latest.currentRevision,
          to: assetRestoreDir
        )

        let manifestURL = assetRestoreDir.appendingPathComponent("manifest.json")
        let manifestData = try Data(contentsOf: manifestURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode(ArchiveManifest.self, from: manifestData)

        var verifiedFiles: [String] = []
        var fileError: String?
        for comp in manifest.components {
          let fURL = assetRestoreDir.appendingPathComponent(comp.filename)
          guard FileManager.default.fileExists(atPath: fURL.path) else {
            fileError = "Restored file missing: \(comp.filename)"
            break
          }
          let actualSha = try DigestUtils.sha256Hex(fileURL: fURL)
          if actualSha != comp.sha256 {
            fileError = "SHA-256 mismatch on restored \(comp.filename)"
            break
          }
          verifiedFiles.append(comp.filename)
        }

        let xmpURL = assetRestoreDir.appendingPathComponent("metadata.xmp")
        let parsedXMP =
          FileManager.default.fileExists(atPath: xmpURL.path)
          ? (try? XMPReader.parse(fileURL: xmpURL))
          : nil

        if let fileError {
          failed += 1
          results.append(
            RestoredAssetVerification(
              relativeAssetDir: relDir,
              revisionName: latest.currentRevision,
              verifiedFiles: verifiedFiles,
              xmpAssetIdentifier: parsedXMP?.assetIdentifier,
              xmpCaption: parsedXMP?.description,
              xmpDateCreatedISO: parsedXMP?.dateCreatedISO,
              passed: false,
              failureReason: fileError
            ))
        } else {
          passed += 1
          results.append(
            RestoredAssetVerification(
              relativeAssetDir: relDir,
              revisionName: latest.currentRevision,
              verifiedFiles: verifiedFiles,
              xmpAssetIdentifier: parsedXMP?.assetIdentifier,
              xmpCaption: parsedXMP?.description,
              xmpDateCreatedISO: parsedXMP?.dateCreatedISO,
              passed: true,
              failureReason: nil
            ))
        }
      } catch {
        failed += 1
        results.append(
          RestoredAssetVerification(
            relativeAssetDir: relDir,
            revisionName: "unknown",
            verifiedFiles: [],
            xmpAssetIdentifier: nil,
            xmpCaption: nil,
            xmpDateCreatedISO: nil,
            passed: false,
            failureReason: error.localizedDescription
          ))
      }
    }

    return RestoreVerificationReport(
      sourceLabel: label,
      sourceRootPath: sourceRootPath,
      sampledAssetCount: results.count,
      passedCount: passed,
      failedCount: failed,
      assets: results
    )
  }
}
