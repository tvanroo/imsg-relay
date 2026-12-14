import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

public final class AtomicFilesystemDestination: ArchiveDestination, @unchecked Sendable {
  public let id: String
  public let name: String
  public let kind: DestinationKind
  public let rootURL: URL
  public let shareEndpoints: [NetworkShareEndpoint]
  public let archiveSubpath: String
  public let autoMountEnabled: Bool
  public let requireNetworkFilesystem: Bool
  public let expectedVolumeUUID: String?
  public let faultInjector: FaultInjector?
  public let mountManager: (any NetworkMountManaging)?

  private let filesystemTypeProvider: @Sendable (URL) -> String?
  private let volumeUUIDProvider: @Sendable (URL) -> String?
  private let rootLock = NSLock()
  private var resolvedRootURL: URL

  public init(
    id: String,
    name: String,
    kind: DestinationKind = .smbNAS,
    rootURL: URL,
    shareEndpoints: [NetworkShareEndpoint] = [],
    archiveSubpath: String = "",
    autoMountEnabled: Bool = true,
    requireNetworkFilesystem: Bool = false,
    expectedVolumeUUID: String? = nil,
    faultInjector: FaultInjector? = nil,
    mountManager: (any NetworkMountManaging)? = NetworkMountManager.shared,
    filesystemTypeProvider: (@Sendable (URL) -> String?)? = nil,
    volumeUUIDProvider: (@Sendable (URL) -> String?)? = nil
  ) {
    self.id = id
    self.name = name
    self.kind = kind
    self.rootURL = rootURL
    self.resolvedRootURL = rootURL
    self.shareEndpoints = shareEndpoints
    self.archiveSubpath = archiveSubpath
    self.autoMountEnabled = autoMountEnabled
    self.requireNetworkFilesystem = requireNetworkFilesystem
    self.expectedVolumeUUID = expectedVolumeUUID
    self.faultInjector = faultInjector
    self.mountManager = shareEndpoints.isEmpty ? nil : mountManager
    self.filesystemTypeProvider = filesystemTypeProvider ?? Self.defaultFilesystemType
    self.volumeUUIDProvider = volumeUUIDProvider ?? Self.defaultVolumeUUID
  }

  public func currentArchiveRootURL() -> URL {
    rootLock.withLock { resolvedRootURL }
  }

  public func activeEndpointSummary() async -> String? {
    guard !shareEndpoints.isEmpty, let mountManager,
      let active = await mountManager.activeResolution(for: id)
    else { return nil }
    return "[\(active.endpointLabel)] \(active.shareURL) -> \(active.mountRootURL.path)"
  }

  private func resolveEffectiveRootURL() async throws -> URL {
    if !shareEndpoints.isEmpty, let mountManager {
      let resolution = try await mountManager.resolveArchiveRoot(
        destinationID: id,
        endpoints: shareEndpoints,
        archiveSubpath: archiveSubpath,
        autoMount: autoMountEnabled
      )
      rootLock.withLock {
        resolvedRootURL = resolution.archiveRootURL
      }
      return resolution.archiveRootURL
    }
    return rootURL
  }

  public static func defaultFilesystemType(for url: URL) -> String? {
    var probe = url
    let fm = FileManager.default
    while !fm.fileExists(atPath: probe.path) && probe.path != "/" {
      probe.deleteLastPathComponent()
    }
    var buf = statfs()
    guard statfs(probe.path, &buf) == 0 else { return nil }
    var raw = buf.f_fstypename
    return withUnsafeBytes(of: &raw) { ptr -> String? in
      let bytes = ptr.prefix { $0 != 0 }
      return String(bytes: bytes, encoding: .utf8)?.lowercased()
    }
  }

  public static func defaultVolumeUUID(for url: URL) -> String? {
    var probe = url
    let fm = FileManager.default
    while !fm.fileExists(atPath: probe.path) && probe.path != "/" {
      probe.deleteLastPathComponent()
    }
    return (try? probe.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString
  }

  public func checkHealth() async throws -> DestinationHealth {
    if let faultInjector, await faultInjector.simulateSMBOffline {
      if !shareEndpoints.isEmpty {
        await mountManager?.invalidateActiveEndpoint(
          destinationID: id, reason: "Simulated share offline")
      }
      throw DestinationError.offline("\(name) (\(currentArchiveRootURL().path))")
    }

    let effectiveRoot = try await resolveEffectiveRootURL()

    let fm = FileManager.default
    let fsType = filesystemTypeProvider(effectiveRoot)
    let allowedNetworkTypes: Set<String> = ["smbfs", "nfs", "afpfs", "webdav", "cifs"]
    if requireNetworkFilesystem {
      let normalized = (fsType ?? "unknown").lowercased()
      guard allowedNetworkTypes.contains(normalized) else {
        throw DestinationError.unmountedStub(path: effectiveRoot.path, actualFilesystem: normalized)
      }
    }

    let volUUID = volumeUUIDProvider(effectiveRoot)
    if let expected = expectedVolumeUUID, !expected.isEmpty {
      guard let actual = volUUID, actual.caseInsensitiveCompare(expected) == .orderedSame else {
        throw DestinationError.wrongVolumeUUID(expected: expected, actual: volUUID)
      }
    }

    var isDir: ObjCBool = false
    if !fm.fileExists(atPath: effectiveRoot.path, isDirectory: &isDir) {
      if requireNetworkFilesystem {
        throw DestinationError.offline("Share root does not exist: \(effectiveRoot.path)")
      }
      try fm.createDirectory(at: effectiveRoot, withIntermediateDirectories: true)
    } else if !isDir.boolValue {
      throw DestinationError.invalidConfiguration(
        "Destination root is not a directory: \(effectiveRoot.path)")
    }

    let writable = fm.isWritableFile(atPath: effectiveRoot.path)
    var endpointNote = ""
    if let summary = await activeEndpointSummary() {
      endpointNote = " • \(summary)"
    }
    return DestinationHealth(
      isReachable: true,
      isWritable: writable,
      filesystemType: fsType,
      volumeUUID: volUUID,
      detail: (writable ? "Ready (\(fsType ?? "local"))" : "Read-only destination") + endpointNote
    )
  }

  @discardableResult
  public func ensureArchiveIdentity() async throws -> ArchiveIdentity {
    _ = try await checkHealth()
    let effectiveRoot = currentArchiveRootURL()
    let identityURL = effectiveRoot.appendingPathComponent(".mac-relay-archive.json")
    let fm = FileManager.default
    if fm.fileExists(atPath: identityURL.path) {
      let data = try Data(contentsOf: identityURL)
      let decoder = JSONDecoder()
      decoder.dateDecodingStrategy = .iso8601
      return try decoder.decode(ArchiveIdentity.self, from: data)
    }
    let identity = ArchiveIdentity()
    try Self.writeJSONAtomically(identity, to: identityURL)
    return identity
  }

  public func publishRevision(
    _ staged: StagedRevision,
    relativeAssetDir: String,
    intentID: String,
    journal: PublicationJournal?,
    faultInjector injectedFault: FaultInjector?
  ) async throws -> PublishOutcome {
    let fi = injectedFault ?? self.faultInjector
    _ = try await checkHealth()
    let effectiveRoot = currentArchiveRootURL()

    let fm = FileManager.default
    let assetDirURL = effectiveRoot.appendingPathComponent(relativeAssetDir, isDirectory: true)
    try fm.createDirectory(at: assetDirURL, withIntermediateDirectories: true)

    let finalDirURL = assetDirURL.appendingPathComponent(staged.revisionName, isDirectory: true)
    if fm.fileExists(atPath: finalDirURL.path) {
      let existing = try await verifyRevision(
        relativeAssetDir: relativeAssetDir, revisionName: staged.revisionName)
      if existing.verified && existing.revisionFingerprint == staged.fingerprint {
        try ensureLatestPointerMatches(
          assetDirURL: assetDirURL,
          staged: staged,
          intentID: intentID
        )
        return .alreadyPresentIdentical(revisionName: staged.revisionName)
      } else {
        let reason = existing.mismatchReason ?? "Fingerprint mismatch at \(finalDirURL.path)"
        return .conflict(existingPath: finalDirURL.path, reason: reason)
      }
    }

    let tmpDirURL = assetDirURL.appendingPathComponent(".tmp.\(intentID)", isDirectory: true)
    if fm.fileExists(atPath: tmpDirURL.path) {
      try fm.removeItem(at: tmpDirURL)
    }
    try fm.createDirectory(at: tmpDirURL, withIntermediateDirectories: true)

    if let journal {
      try? journal.updateState(intentID: intentID, state: .uploading)
    }

    do {
      for filename in staged.filenames {
        if let fi, await fi.consumeSMBMidCopyFailure() {
          if !shareEndpoints.isEmpty {
            await mountManager?.invalidateActiveEndpoint(
              destinationID: id, reason: "Mid-copy disconnect on \(filename)")
          }
          throw SimulatedFaultError.disconnectedMidCopy(filename: filename)
        }
        let src = staged.directoryURL.appendingPathComponent(filename)
        let dst = tmpDirURL.appendingPathComponent(filename)
        if fm.fileExists(atPath: dst.path) {
          try fm.removeItem(at: dst)
        }
        try fm.copyItem(at: src, to: dst)
        try Self.fsyncFile(dst)
      }

      // Read-back verification on destination before rename
      if let expectedManifest = staged.manifest {
        for component in expectedManifest.components {
          let dstFile = tmpDirURL.appendingPathComponent(component.filename)
          let actualHash = try DigestUtils.sha256Hex(fileURL: dstFile)
          guard actualHash == component.sha256 else {
            throw DestinationError.verificationFailed(
              "Read-back SHA-256 mismatch on \(component.filename): expected \(component.sha256), got \(actualHash)"
            )
          }
        }
      }

      Self.fsyncDirectory(tmpDirURL)

      if let fi, await fi.consumeCrashBeforePublish() {
        throw SimulatedFaultError.beforePublish(intentID: intentID)
      }

      if let journal {
        try? journal.updateState(intentID: intentID, state: .publishing)
      }

      if fm.fileExists(atPath: finalDirURL.path) {
        let existing = try await verifyRevision(
          relativeAssetDir: relativeAssetDir, revisionName: staged.revisionName)
        try? fm.removeItem(at: tmpDirURL)
        if existing.verified && existing.revisionFingerprint == staged.fingerprint {
          return .alreadyPresentIdentical(revisionName: staged.revisionName)
        }
        return .conflict(
          existingPath: finalDirURL.path,
          reason: existing.mismatchReason ?? "Concurrent file appeared at \(finalDirURL.path)"
        )
      }

      try fm.moveItem(at: tmpDirURL, to: finalDirURL)
      Self.fsyncDirectory(assetDirURL)

      let pointer = LatestPointer(
        assetID: staged.assetID,
        currentRevision: staged.revisionName,
        revisionNumber: staged.revisionNumber,
        revisionFingerprint: staged.fingerprint,
        updatedAt: Date()
      )
      try Self.writeJSONAtomically(
        pointer,
        to: assetDirURL.appendingPathComponent("latest.json"),
        tempFilename: "latest.json.tmp.\(intentID)"
      )
      Self.fsyncDirectory(assetDirURL)

      if let fi, await fi.consumeCrashAfterPublishBeforeCommit() {
        throw SimulatedFaultError.afterPublishBeforeCommit(intentID: intentID)
      }

      return .published(revisionName: staged.revisionName, verifiedAt: Date())
    } catch let posixErr as POSIXError where Self.isNetworkOrStaleMountPOSIX(posixErr) {
      if !shareEndpoints.isEmpty {
        await mountManager?.invalidateActiveEndpoint(
          destinationID: id, reason: posixErr.localizedDescription)
        throw DestinationError.disconnectedMidCopy(posixErr.localizedDescription)
      }
      throw posixErr
    } catch let nsErr as NSError where Self.isNetworkOrStaleMountNSError(nsErr) {
      if !shareEndpoints.isEmpty {
        await mountManager?.invalidateActiveEndpoint(
          destinationID: id, reason: nsErr.localizedDescription)
        throw DestinationError.disconnectedMidCopy(nsErr.localizedDescription)
      }
      throw nsErr
    }
  }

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

  public func cleanupTemp(relativeAssetDir: String, intentID: String) async {
    let effectiveRoot = currentArchiveRootURL()
    let tmpDir =
      effectiveRoot
      .appendingPathComponent(relativeAssetDir, isDirectory: true)
      .appendingPathComponent(".tmp.\(intentID)", isDirectory: true)
    try? FileManager.default.removeItem(at: tmpDir)
  }

  private func ensureLatestPointerMatches(
    assetDirURL: URL,
    staged: StagedRevision,
    intentID: String
  ) throws {
    let latestURL = assetDirURL.appendingPathComponent("latest.json")
    if FileManager.default.fileExists(atPath: latestURL.path),
      let data = try? Data(contentsOf: latestURL)
    {
      let decoder = JSONDecoder()
      decoder.dateDecodingStrategy = .iso8601
      if let existing = try? decoder.decode(LatestPointer.self, from: data),
        existing.currentRevision == staged.revisionName,
        existing.revisionFingerprint == staged.fingerprint
      {
        return
      }
    }
    let pointer = LatestPointer(
      assetID: staged.assetID,
      currentRevision: staged.revisionName,
      revisionNumber: staged.revisionNumber,
      revisionFingerprint: staged.fingerprint,
      updatedAt: Date()
    )
    try Self.writeJSONAtomically(
      pointer, to: latestURL, tempFilename: "latest.json.tmp.\(intentID)")
  }

  private static func isNetworkOrStaleMountPOSIX(_ err: POSIXError) -> Bool {
    switch err.code {
    case .ESTALE, .EIO, .ETIMEDOUT, .ENOTCONN, .EHOSTUNREACH, .ENETUNREACH, .EHOSTDOWN, .EPIPE,
      .ECONNRESET:
      return true
    default:
      return false
    }
  }

  private static func isNetworkOrStaleMountNSError(_ err: NSError) -> Bool {
    if err.domain == NSPOSIXErrorDomain {
      let posixCodes: Set<Int> = [
        Int(ESTALE), Int(EIO), Int(ETIMEDOUT), Int(ENOTCONN),
        Int(EHOSTUNREACH), Int(ENETUNREACH), Int(EHOSTDOWN), Int(EPIPE), Int(ECONNRESET),
      ]
      return posixCodes.contains(err.code)
    }
    if err.domain == NSCocoaErrorDomain {
      let underlying = err.userInfo[NSUnderlyingErrorKey] as? NSError
      if let underlying, isNetworkOrStaleMountNSError(underlying) {
        return true
      }
    }
    return false
  }

  private static func writeJSONAtomically<T: Encodable>(
    _ value: T,
    to destination: URL,
    tempFilename: String? = nil
  ) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    let data = try encoder.encode(value)
    let dir = destination.deletingLastPathComponent()
    let tmp = dir.appendingPathComponent(
      tempFilename ?? ".\(destination.lastPathComponent).tmp.\(UUID().uuidString)")
    try data.write(to: tmp)
    try fsyncFile(tmp)
    let fm = FileManager.default
    if fm.fileExists(atPath: destination.path) {
      _ = try fm.replaceItemAt(destination, withItemAt: tmp)
    } else {
      try fm.moveItem(at: tmp, to: destination)
    }
  }

  private static func fsyncFile(_ url: URL) throws {
    let fd = open(url.path, O_RDONLY)
    guard fd >= 0 else { return }
    defer { close(fd) }
    _ = fsync(fd)
  }

  private static func fsyncDirectory(_ url: URL) {
    let fd = open(url.path, O_RDONLY)
    guard fd >= 0 else { return }
    defer { close(fd) }
    _ = fsync(fd)
  }
}
