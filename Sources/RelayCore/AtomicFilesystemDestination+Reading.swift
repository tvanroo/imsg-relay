import Foundation

extension AtomicFilesystemDestination {
  public func readLatestPointer(relativeAssetDir: String) async throws -> LatestPointer? {
    _ = try await checkHealth()
    let effectiveRoot = currentArchiveRootURL()
    let url =
      effectiveRoot
      .appendingPathComponent(relativeAssetDir, isDirectory: true)
      .appendingPathComponent("latest.json")
    guard FileManager.default.fileExists(atPath: url.path) else {
      return nil
    }
    let data = try Data(contentsOf: url)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try decoder.decode(LatestPointer.self, from: data)
  }

  public func verifyRevision(relativeAssetDir: String, revisionName: String) async throws
    -> RevisionVerificationResult
  {
    _ = try await checkHealth()
    let effectiveRoot = currentArchiveRootURL()
    let revDir =
      effectiveRoot
      .appendingPathComponent(relativeAssetDir, isDirectory: true)
      .appendingPathComponent(revisionName, isDirectory: true)
    let manifestURL = revDir.appendingPathComponent("manifest.json")
    guard FileManager.default.fileExists(atPath: manifestURL.path) else {
      return RevisionVerificationResult(
        verified: false, mismatchReason: "Missing manifest.json at \(revDir.path)")
    }

    let manifestData: Data
    let manifest: ArchiveManifest
    do {
      manifestData = try Data(contentsOf: manifestURL)
      let decoder = JSONDecoder()
      decoder.dateDecodingStrategy = .iso8601
      manifest = try decoder.decode(ArchiveManifest.self, from: manifestData)
    } catch {
      return RevisionVerificationResult(
        verified: false, mismatchReason: "Invalid manifest.json: \(error.localizedDescription)")
    }

    var verifiedFiles: [String] = []
    for component in manifest.components {
      let fileURL = revDir.appendingPathComponent(component.filename)
      guard FileManager.default.fileExists(atPath: fileURL.path) else {
        return RevisionVerificationResult(
          verified: false,
          revisionFingerprint: manifest.revisionFingerprint,
          verifiedFiles: verifiedFiles,
          mismatchReason: "Missing component \(component.filename)"
        )
      }
      let actualHash = try DigestUtils.sha256Hex(fileURL: fileURL)
      guard actualHash == component.sha256 else {
        return RevisionVerificationResult(
          verified: false,
          revisionFingerprint: manifest.revisionFingerprint,
          verifiedFiles: verifiedFiles,
          mismatchReason:
            "SHA-256 mismatch on \(component.filename) (expected \(component.sha256), got \(actualHash))"
        )
      }
      verifiedFiles.append(component.filename)
    }

    return RevisionVerificationResult(
      verified: true,
      revisionFingerprint: manifest.revisionFingerprint,
      verifiedFiles: verifiedFiles,
      mismatchReason: nil
    )
  }

  public func listAssetDirectories() async throws -> [String] {
    _ = try await checkHealth()
    return Self.scanAssetDirectories(rootURL: currentArchiveRootURL())
  }

  private static func scanAssetDirectories(rootURL: URL) -> [String] {
    let fm = FileManager.default
    let rootStandard = rootURL.standardizedFileURL.path
    guard
      let enumerator = fm.enumerator(
        at: rootURL,
        includingPropertiesForKeys: [.isDirectoryKey],
        options: [.skipsHiddenFiles]
      )
    else {
      return []
    }
    var results: [String] = []
    for case let url as URL in enumerator {
      if url.lastPathComponent == "latest.json" {
        let assetDir = url.deletingLastPathComponent().standardizedFileURL.path
        if assetDir.hasPrefix(rootStandard + "/") {
          let rel = String(assetDir.dropFirst(rootStandard.count + 1))
          results.append(rel)
        }
        enumerator.skipDescendants()
      } else if url.lastPathComponent.hasPrefix("rev-") || url.lastPathComponent.hasPrefix(".tmp.")
      {
        enumerator.skipDescendants()
      }
    }
    return results.sorted()
  }

  public func restoreRevision(relativeAssetDir: String, revisionName: String, to localDir: URL)
    async throws
  {
    _ = try await checkHealth()
    let effectiveRoot = currentArchiveRootURL()
    let verification = try await verifyRevision(
      relativeAssetDir: relativeAssetDir, revisionName: revisionName)
    guard verification.verified else {
      throw DestinationError.verificationFailed(
        verification.mismatchReason ?? "Revision failed verification prior to restore")
    }

    let revDir =
      effectiveRoot
      .appendingPathComponent(relativeAssetDir, isDirectory: true)
      .appendingPathComponent(revisionName, isDirectory: true)
    let fm = FileManager.default
    try fm.createDirectory(at: localDir, withIntermediateDirectories: true)
    let items = try fm.contentsOfDirectory(at: revDir, includingPropertiesForKeys: nil)
    for src in items {
      let dst = localDir.appendingPathComponent(src.lastPathComponent)
      if fm.fileExists(atPath: dst.path) {
        try fm.removeItem(at: dst)
      }
      try fm.copyItem(at: src, to: dst)
    }
  }
}
