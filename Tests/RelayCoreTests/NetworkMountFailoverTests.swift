import Foundation
import Testing

@testable import RelayCore

private final class MockReachabilityProbe: EndpointReachabilityProbing, @unchecked Sendable {
  private let lock = NSLock()
  private var reachableHosts: Set<String>
  private(set) var probeCalls: [String] = []

  init(reachableHosts: Set<String>) {
    self.reachableHosts = reachableHosts
  }

  func setReachable(_ host: String, _ ok: Bool) {
    lock.withLock {
      if ok {
        reachableHosts.insert(host)
      } else {
        reachableHosts.remove(host)
      }
    }
  }

  func isReachable(host: String, port: UInt16, timeoutSeconds: Double) async -> Bool {
    lock.withLock {
      probeCalls.append("\(host):\(port)")
      return reachableHosts.contains(host)
    }
  }
}

private final class MockMountState: SystemMountTableProviding, ShareMountDriver, @unchecked Sendable
{
  private let lock = NSLock()
  private var mounts: [ActiveSystemMount] = []
  private(set) var mountCalls: [(url: String, mountPoint: String)] = []
  private(set) var unmountCalls: [String] = []
  private var failingHosts: Set<String> = []

  func setSystemMounts(_ newMounts: [ActiveSystemMount]) {
    lock.withLock { mounts = newMounts }
  }

  func setHostFailsMount(_ host: String, _ fails: Bool) {
    lock.withLock {
      if fails {
        failingHosts.insert(host)
      } else {
        failingHosts.remove(host)
      }
    }
  }

  func activeMounts() -> [ActiveSystemMount] {
    lock.withLock { mounts }
  }

  func mount(url: URL, at mountPoint: URL, username: String?, password: String?) async throws
    -> URL
  {
    let host = url.host ?? ""
    let shouldFail = lock.withLock { () -> Bool in
      mountCalls.append((url.absoluteString, mountPoint.path))
      return failingHosts.contains(host)
    }
    if shouldFail {
      throw DestinationError.offline("Simulated mount failure for \(host)")
    }
    try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
    let fsType = (url.scheme ?? "").lowercased() == "nfs" ? "nfs" : "smbfs"
    let source =
      fsType == "nfs" ? "\(host):\(url.path)" : "//\(host)\(url.path)"
    lock.withLock {
      mounts.removeAll { $0.mountPoint == mountPoint.path }
      mounts.append(
        ActiveSystemMount(source: source, mountPoint: mountPoint.path, filesystemType: fsType))
    }
    return mountPoint
  }

  func unmount(mountPoint: URL) async {
    lock.withLock {
      unmountCalls.append(mountPoint.path)
      mounts.removeAll { $0.mountPoint == mountPoint.path }
    }
  }
}

@Suite("Network Mount & Multi-Endpoint Failover Tests")
struct NetworkMountFailoverTests {
  private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("mac-relay-netmount-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func sampleEndpoints() -> [NetworkShareEndpoint] {
    [
      NetworkShareEndpoint(
        id: "lan", label: "Home LAN", shareURL: "nfs://192.0.2.10/export/shared"),
      NetworkShareEndpoint(
        id: "ts", label: "Tailscale", shareURL: "nfs://100.64.0.10/export/shared"),
    ]
  }

  private func makeStagedRevision(in temp: URL, assetID: String = "asset-nf-1", revNum: Int = 1)
    throws -> StagedRevision
  {
    let stageDir = temp.appendingPathComponent("stage-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)

    let payload = Data("nfs-failover-payload-\(revNum)".utf8)
    try payload.write(to: stageDir.appendingPathComponent("original.heic"))
    let sha = DigestUtils.sha256Hex(data: payload)

    let revName = "rev-\(String(format: "%04d", revNum))_aaaaaaaa"
    let manifestStub = ArchiveManifest(
      assetID: assetID,
      revisionName: revName,
      revisionNumber: revNum,
      revisionFingerprint: "fp-\(revNum)",
      effectiveCreationDate: Date(timeIntervalSince1970: 1_700_000_000),
      mediaType: "image",
      components: [
        ManifestComponent(
          role: "original_photo", filename: "original.heic", byteSize: Int64(payload.count),
          sha256: sha)
      ]
    )
    let enc = JSONEncoder()
    enc.dateEncodingStrategy = .iso8601
    let manifestData = try enc.encode(manifestStub)
    try manifestData.write(to: stageDir.appendingPathComponent("manifest.json"))
    let manifestSha = DigestUtils.sha256Hex(data: manifestData)

    let fullManifest = ArchiveManifest(
      assetID: assetID,
      revisionName: revName,
      revisionNumber: revNum,
      revisionFingerprint: "fp-\(revNum)",
      effectiveCreationDate: Date(timeIntervalSince1970: 1_700_000_000),
      mediaType: "image",
      components: [
        ManifestComponent(
          role: "original_photo", filename: "original.heic", byteSize: Int64(payload.count),
          sha256: sha),
        ManifestComponent(
          role: "manifest", filename: "manifest.json", byteSize: Int64(manifestData.count),
          sha256: manifestSha),
      ]
    )

    return StagedRevision(
      assetID: assetID,
      revisionName: revName,
      revisionNumber: revNum,
      fingerprint: "fp-\(revNum)",
      directoryURL: stageDir,
      filenames: ["original.heic", "manifest.json"],
      manifest: fullManifest
    )
  }

  @Test("1. Mounts primary endpoint and creates archive subpath automatically")
  func primaryMountAndSubpathCreation() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let reach = MockReachabilityProbe(reachableHosts: ["192.0.2.10", "100.64.0.10"])
    let driver = MockMountState()
    let manager = NetworkMountManager(
      managedMountsRoot: temp.appendingPathComponent("managed-mounts", isDirectory: true),
      reachability: reach,
      mountTable: driver,
      driver: driver
    )

    let res = try await manager.resolveArchiveRoot(
      destinationID: "nas-main",
      endpoints: sampleEndpoints(),
      archiveSubpath: "mac-relay-archive",
      autoMount: true
    )

    #expect(res.endpointID == "lan")
    #expect(res.endpointLabel == "Home LAN")
    #expect(res.reusedExistingMount == false)
    #expect(res.archiveRootURL.lastPathComponent == "mac-relay-archive")
    #expect(FileManager.default.fileExists(atPath: res.archiveRootURL.path))
    #expect(driver.mountCalls.count == 1)
  }

  @Test("2. Stays sticky on healthy active endpoint without flapping or remounting")
  func stickyActiveEndpoint() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let reach = MockReachabilityProbe(reachableHosts: ["192.0.2.10", "100.64.0.10"])
    let driver = MockMountState()
    let manager = NetworkMountManager(
      managedMountsRoot: temp.appendingPathComponent("managed-mounts", isDirectory: true),
      reachability: reach,
      mountTable: driver,
      driver: driver
    )

    let first = try await manager.resolveArchiveRoot(
      destinationID: "nas-main",
      endpoints: sampleEndpoints(),
      archiveSubpath: "mac-relay-archive",
      autoMount: true
    )
    let second = try await manager.resolveArchiveRoot(
      destinationID: "nas-main",
      endpoints: sampleEndpoints(),
      archiveSubpath: "mac-relay-archive",
      autoMount: true
    )

    #expect(first == second)
    #expect(driver.mountCalls.count == 1)
  }

  @Test("3. Seamlessly fails over to secondary Tailscale endpoint when primary LAN is unreachable")
  func seamlessFailoverToSecondary() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let reach = MockReachabilityProbe(reachableHosts: ["100.64.0.10"])
    let driver = MockMountState()
    let manager = NetworkMountManager(
      managedMountsRoot: temp.appendingPathComponent("managed-mounts", isDirectory: true),
      reachability: reach,
      mountTable: driver,
      driver: driver
    )

    let res = try await manager.resolveArchiveRoot(
      destinationID: "nas-main",
      endpoints: sampleEndpoints(),
      archiveSubpath: "mac-relay-archive",
      autoMount: true
    )

    #expect(res.endpointID == "ts")
    #expect(res.endpointLabel == "Tailscale")
    #expect(driver.mountCalls.count == 1)
    #expect(driver.mountCalls[0].url.contains("100.64.0.10"))

    // Once active on Tailscale, stays sticky there even if LAN recovers (no flapping)
    reach.setReachable("192.0.2.10", true)
    let stillSticky = try await manager.resolveArchiveRoot(
      destinationID: "nas-main",
      endpoints: sampleEndpoints(),
      archiveSubpath: "mac-relay-archive",
      autoMount: true
    )
    #expect(stillSticky.endpointID == "ts")
    #expect(driver.mountCalls.count == 1)
  }

  @Test(
    "4. Reuses existing matching OS NFS mount without redundant mount or unmounting it on invalidate"
  )
  func reusesExistingSystemMount() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let existingMount = temp.appendingPathComponent("Volumes/SharedNAS", isDirectory: true)
    try FileManager.default.createDirectory(at: existingMount, withIntermediateDirectories: true)

    let reach = MockReachabilityProbe(reachableHosts: ["192.0.2.10"])
    let driver = MockMountState()
    driver.setSystemMounts([
      ActiveSystemMount(
        source: "192.0.2.10:/export/shared",
        mountPoint: existingMount.path,
        filesystemType: "nfs"
      )
    ])

    let manager = NetworkMountManager(
      managedMountsRoot: temp.appendingPathComponent("managed-mounts", isDirectory: true),
      reachability: reach,
      mountTable: driver,
      driver: driver
    )

    let res = try await manager.resolveArchiveRoot(
      destinationID: "nas-main",
      endpoints: sampleEndpoints(),
      archiveSubpath: "mac-relay-archive",
      autoMount: true
    )

    #expect(res.reusedExistingMount == true)
    #expect(res.mountRootURL.standardizedFileURL.path == existingMount.standardizedFileURL.path)
    #expect(driver.mountCalls.isEmpty)

    await manager.invalidateActiveEndpoint(
      destinationID: "nas-main", reason: "Simulated disconnect")
    #expect(driver.unmountCalls.isEmpty)
  }

  @Test("5. Fails closed with DestinationError.offline when all endpoints are unreachable")
  func failsClosedWhenAllEndpointsUnreachable() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let reach = MockReachabilityProbe(reachableHosts: [])
    let driver = MockMountState()
    let manager = NetworkMountManager(
      managedMountsRoot: temp.appendingPathComponent("managed-mounts", isDirectory: true),
      reachability: reach,
      mountTable: driver,
      driver: driver
    )

    let dest = AtomicFilesystemDestination(
      id: "nas-main",
      name: "NAS Shared",
      kind: .smbNAS,
      rootURL: temp.appendingPathComponent("unmounted-fallback"),
      shareEndpoints: sampleEndpoints(),
      archiveSubpath: "mac-relay-archive",
      autoMountEnabled: true,
      requireNetworkFilesystem: true,
      mountManager: manager,
      filesystemTypeProvider: { url in
        driver.activeMounts().first { url.path.hasPrefix($0.mountPoint) }?.filesystemType
      }
    )

    var threwOffline = false
    do {
      _ = try await dest.checkHealth()
    } catch let err as DestinationError {
      if case .offline = err {
        threwOffline = true
      }
    }
    #expect(threwOffline)
    #expect(
      FileManager.default.fileExists(atPath: temp.appendingPathComponent("unmounted-fallback").path)
        == false)
  }

  @Test(
    "6. Invalidates active LAN endpoint on mid-copy disconnect and fails over to Tailscale to publish"
  )
  func midCopyDisconnectFailsOverCleanly() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let reach = MockReachabilityProbe(reachableHosts: ["192.0.2.10", "100.64.0.10"])
    let driver = MockMountState()
    let manager = NetworkMountManager(
      managedMountsRoot: temp.appendingPathComponent("managed-mounts", isDirectory: true),
      reachability: reach,
      mountTable: driver,
      driver: driver
    )

    let faultInjector = FaultInjector()
    let dest = AtomicFilesystemDestination(
      id: "nas-main",
      name: "NAS Shared",
      kind: .smbNAS,
      rootURL: temp.appendingPathComponent("fallback"),
      shareEndpoints: sampleEndpoints(),
      archiveSubpath: "mac-relay-archive",
      autoMountEnabled: true,
      requireNetworkFilesystem: true,
      faultInjector: faultInjector,
      mountManager: manager,
      filesystemTypeProvider: { url in
        driver.activeMounts().first { url.path.hasPrefix($0.mountPoint) }?.filesystemType
      }
    )

    // Warm primary LAN mount
    let initialHealth = try await dest.checkHealth()
    #expect(initialHealth.isReachable == true)
    #expect(initialHealth.isWritable == true)
    #expect(await dest.activeEndpointSummary()?.contains("Home LAN") == true)

    let journal = try PublicationJournal(path: ":memory:")
    let staged = try makeStagedRevision(in: temp)

    // Inject 1 mid-copy SMB/NFS disconnect while LAN is active
    await faultInjector.setFailSMBMidCopyCount(1)

    var threwDisconnect = false
    do {
      _ = try await dest.publishRevision(
        staged,
        relativeAssetDir: "2023/11/2023-11-14_nf1",
        intentID: "intent-nf-1",
        journal: journal,
        faultInjector: faultInjector
      )
    } catch let err as SimulatedFaultError {
      if case .disconnectedMidCopy = err {
        threwDisconnect = true
      }
    }
    #expect(threwDisconnect)
    #expect(driver.unmountCalls.count == 1)
    #expect(await manager.activeResolution(for: "nas-main") == nil)

    // LAN is now unreachable -> retry publish fails over to Tailscale seamlessly!
    reach.setReachable("192.0.2.10", false)
    let outcome = try await dest.publishRevision(
      staged,
      relativeAssetDir: "2023/11/2023-11-14_nf1",
      intentID: "intent-nf-1",
      journal: journal,
      faultInjector: faultInjector
    )

    guard case .published(let revName, _) = outcome else {
      Issue.record("Expected published outcome, got \(outcome)")
      return
    }
    #expect(revName == staged.revisionName)
    #expect(await dest.activeEndpointSummary()?.contains("Tailscale") == true)
    let ver = try await dest.verifyRevision(
      relativeAssetDir: "2023/11/2023-11-14_nf1",
      revisionName: staged.revisionName
    )
    #expect(ver.verified == true)
  }
}
