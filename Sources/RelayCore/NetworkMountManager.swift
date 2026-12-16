import Foundation

#if os(macOS)
  import Darwin
  import NetFS
  import Network
#endif

public struct ActiveSystemMount: Sendable, Equatable {
  public let source: String
  public let mountPoint: String
  public let filesystemType: String

  public init(source: String, mountPoint: String, filesystemType: String) {
    self.source = source
    self.mountPoint = mountPoint
    self.filesystemType = filesystemType
  }
}

public struct MountedEndpointResolution: Sendable, Equatable {
  public let endpointID: String
  public let endpointLabel: String
  public let shareURL: String
  public let mountRootURL: URL
  public let archiveRootURL: URL
  public let reusedExistingMount: Bool

  public init(
    endpointID: String,
    endpointLabel: String,
    shareURL: String,
    mountRootURL: URL,
    archiveRootURL: URL,
    reusedExistingMount: Bool
  ) {
    self.endpointID = endpointID
    self.endpointLabel = endpointLabel
    self.shareURL = shareURL
    self.mountRootURL = mountRootURL
    self.archiveRootURL = archiveRootURL
    self.reusedExistingMount = reusedExistingMount
  }
}

public protocol EndpointReachabilityProbing: Sendable {
  func isReachable(host: String, port: UInt16, timeoutSeconds: Double) async -> Bool
}

public protocol SystemMountTableProviding: Sendable {
  func activeMounts() -> [ActiveSystemMount]
}

public protocol ShareMountDriver: Sendable {
  func mount(url: URL, at mountPoint: URL, username: String?, password: String?) async throws -> URL
  func unmount(mountPoint: URL) async
}

public protocol NetworkMountManaging: Actor {
  func resolveArchiveRoot(
    destinationID: String,
    endpoints: [NetworkShareEndpoint],
    archiveSubpath: String,
    autoMount: Bool
  ) async throws -> MountedEndpointResolution

  func invalidateActiveEndpoint(destinationID: String, reason: String) async
  func activeResolution(for destinationID: String) async -> MountedEndpointResolution?
}

// MARK: - Live macOS Implementations

public struct LiveTCPReachabilityProbe: EndpointReachabilityProbing {
  public init() {}

  public func isReachable(host: String, port: UInt16, timeoutSeconds: Double = 1.5) async -> Bool {
    #if os(macOS)
      guard !host.isEmpty, let nwPort = NWEndpoint.Port(rawValue: port) else {
        return false
      }
      final class ProbeState: @unchecked Sendable {
        private let lock = NSLock()
        private var resumed = false
        private let connection: NWConnection
        private let continuation: CheckedContinuation<Bool, Never>

        init(connection: NWConnection, continuation: CheckedContinuation<Bool, Never>) {
          self.connection = connection
          self.continuation = continuation
        }

        func finish(_ ok: Bool) {
          let shouldResume = lock.withLock { () -> Bool in
            if resumed { return false }
            resumed = true
            return true
          }
          if shouldResume {
            connection.cancel()
            continuation.resume(returning: ok)
          }
        }
      }

      return await withCheckedContinuation { continuation in
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let state = ProbeState(connection: connection, continuation: continuation)

        let queue = DispatchQueue(label: "com.mac-relay.tcp-probe")
        connection.stateUpdateHandler = { connState in
          switch connState {
          case .ready:
            state.finish(true)
          case .failed, .cancelled:
            state.finish(false)
          default:
            break
          }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + max(0.3, timeoutSeconds)) {
          state.finish(false)
        }
      }
    #else
      return false
    #endif
  }
}

public struct LiveSystemMountTableProvider: SystemMountTableProviding {
  public init() {}

  public func activeMounts() -> [ActiveSystemMount] {
    #if os(macOS)
      var fsList: UnsafeMutablePointer<statfs>?
      let count = Int(getmntinfo(&fsList, MNT_NOWAIT))
      guard count > 0, let ptr = fsList else { return [] }
      let buffer = UnsafeBufferPointer(start: ptr, count: count)
      var results: [ActiveSystemMount] = []
      results.reserveCapacity(count)

      for entry in buffer {
        let fsType = Self.cString(entry.f_fstypename).lowercased()
        let mntOn = Self.cString(entry.f_mntonname)
        let mntFrom = Self.cString(entry.f_mntfromname)
        results.append(
          ActiveSystemMount(source: mntFrom, mountPoint: mntOn, filesystemType: fsType))
      }
      return results
    #else
      return []
    #endif
  }

  #if os(macOS)
    private static func cString<T>(_ tuple: T) -> String {
      withUnsafeBytes(of: tuple) { raw -> String in
        let bytes = raw.prefix { $0 != 0 }
        return String(decoding: bytes, as: UTF8.self)
      }
    }
  #endif
}

public struct LiveNetFSMountDriver: ShareMountDriver {
  public init() {}

  public func mount(url: URL, at mountPoint: URL, username: String?, password: String?) async throws
    -> URL
  {
    #if os(macOS)
      try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
      return try await Task.detached(priority: .userInitiated) {
        let openOptions = NSMutableDictionary()
        openOptions["UIOption" as NSString] = "NoUI" as NSString

        let mountOptions = NSMutableDictionary()
        mountOptions[kNetFSSoftMountKey as NSString] = true as NSNumber
        mountOptions[kNetFSMountFlagsKey as NSString] = Int(MNT_DONTBROWSE) as NSNumber
        mountOptions[kNetFSMountAtMountDirKey as NSString] = true as NSNumber

        var mountpointsRef: Unmanaged<CFArray>?
        let status = NetFSMountURLSync(
          url as CFURL,
          mountPoint as CFURL,
          username as CFString?,
          password as CFString?,
          openOptions as CFMutableDictionary,
          mountOptions as CFMutableDictionary,
          &mountpointsRef
        )

        if status != 0 {
          if let arr = mountpointsRef?.takeRetainedValue() {
            _ = arr
          }
          let isNFS = url.scheme?.lowercased() == "nfs"
          if isNFS && (status == EACCES || status == EPERM || status == 13 || status == 1) {
            throw DestinationError.offline(
              "NetFS NFS mount denied for \(url.absoluteString) (errno=\(status)). "
                + "Add 'nfs.client.mount.options = vers=3,tcp,resvport' to /etc/nfs.conf or export with 'insecure'."
            )
          }
          throw DestinationError.offline(
            "NetFS mount failed for \(url.absoluteString) (status=\(status))."
          )
        }

        if let cfArray = mountpointsRef?.takeRetainedValue() as? [String],
          let firstPath = cfArray.first,
          !firstPath.isEmpty
        {
          return URL(fileURLWithPath: firstPath, isDirectory: true)
        }
        return mountPoint
      }.value
    #else
      throw DestinationError.invalidConfiguration("NetFS mounting is only supported on macOS.")
    #endif
  }

  public func unmount(mountPoint: URL) async {
    #if os(macOS)
      await Task.detached(priority: .utility) {
        _ = Darwin.unmount(mountPoint.path, MNT_FORCE)
      }.value
    #endif
  }
}

// MARK: - NetworkMountManager Actor

public actor NetworkMountManager: NetworkMountManaging {
  public static let shared = NetworkMountManager()

  private let managedMountsRoot: URL
  private let reachability: any EndpointReachabilityProbing
  private let mountTable: any SystemMountTableProviding
  private let driver: any ShareMountDriver
  private let probeTimeoutSeconds: Double

  private var activeByDestination: [String: MountedEndpointResolution] = [:]
  private var lastFailedEndpointIDByDestination: [String: String] = [:]

  public init(
    managedMountsRoot: URL = RelayCorePaths.managedMountsDirectory,
    reachability: any EndpointReachabilityProbing = LiveTCPReachabilityProbe(),
    mountTable: any SystemMountTableProviding = LiveSystemMountTableProvider(),
    driver: any ShareMountDriver = LiveNetFSMountDriver(),
    probeTimeoutSeconds: Double = 1.5
  ) {
    self.managedMountsRoot = managedMountsRoot
    self.reachability = reachability
    self.mountTable = mountTable
    self.driver = driver
    self.probeTimeoutSeconds = probeTimeoutSeconds
  }

  public func activeResolution(for destinationID: String) async -> MountedEndpointResolution? {
    activeByDestination[destinationID]
  }

  public func invalidateActiveEndpoint(destinationID: String, reason: String) async {
    guard let current = activeByDestination.removeValue(forKey: destinationID) else {
      return
    }
    lastFailedEndpointIDByDestination[destinationID] = current.endpointID
    if !current.reusedExistingMount {
      await driver.unmount(mountPoint: current.mountRootURL)
    }
  }

  public func resolveArchiveRoot(
    destinationID: String,
    endpoints: [NetworkShareEndpoint],
    archiveSubpath: String,
    autoMount: Bool
  ) async throws -> MountedEndpointResolution {
    guard !endpoints.isEmpty else {
      throw DestinationError.invalidConfiguration(
        "No network share endpoints configured for destination '\(destinationID)'.")
    }

    // 1. Sticky active check: never switch purely for performance if current endpoint is healthy!
    if let active = activeByDestination[destinationID] {
      if await isMountStillHealthy(active) {
        return active
      }
      await invalidateActiveEndpoint(
        destinationID: destinationID,
        reason: "Active mount became unreachable or stale"
      )
    }

    // 2. Build ordered failover list (if an endpoint just failed, try remaining endpoints first!)
    let failedID = lastFailedEndpointIDByDestination[destinationID]
    let candidates: [NetworkShareEndpoint]
    if let failedID, endpoints.count > 1 {
      candidates = endpoints.filter { $0.id != failedID } + endpoints.filter { $0.id == failedID }
    } else {
      candidates = endpoints
    }

    var attemptErrors: [String] = []
    let activeMounts = mountTable.activeMounts()

    for endpoint in candidates {
      guard
        let url = URL(string: endpoint.shareURL.trimmingCharacters(in: .whitespacesAndNewlines)),
        let host = url.host,
        !host.isEmpty
      else {
        attemptErrors.append("[\(endpoint.label)] Invalid URL '\(endpoint.shareURL)'")
        continue
      }

      let port = Self.defaultPort(for: url)
      let reachable = await reachability.isReachable(
        host: host, port: port, timeoutSeconds: probeTimeoutSeconds)
      guard reachable else {
        attemptErrors.append("[\(endpoint.label)] \(host):\(port) unreachable")
        continue
      }

      // Check if an equivalent network share is already mounted (e.g., autofs / /Volumes/SharedNAS)
      if let existing = Self.findMatchingSystemMount(url: url, in: activeMounts) {
        let mountURL = URL(fileURLWithPath: existing.mountPoint, isDirectory: true)
        if let archiveURL = Self.prepareArchiveRoot(mountURL: mountURL, subpath: archiveSubpath) {
          let resolution = MountedEndpointResolution(
            endpointID: endpoint.id,
            endpointLabel: endpoint.label,
            shareURL: endpoint.shareURL,
            mountRootURL: mountURL,
            archiveRootURL: archiveURL,
            reusedExistingMount: true
          )
          activeByDestination[destinationID] = resolution
          lastFailedEndpointIDByDestination.removeValue(forKey: destinationID)
          return resolution
        }
      }

      guard autoMount else {
        attemptErrors.append("[\(endpoint.label)] Not mounted and autoMount=false")
        continue
      }

      let managedMountDir =
        managedMountsRoot
        .appendingPathComponent(Self.sanitizeSegment(destinationID), isDirectory: true)
        .appendingPathComponent(Self.sanitizeSegment(endpoint.id), isDirectory: true)

      do {
        let mountedAt = try await driver.mount(
          url: url, at: managedMountDir, username: nil, password: nil)
        guard let archiveURL = Self.prepareArchiveRoot(mountURL: mountedAt, subpath: archiveSubpath)
        else {
          attemptErrors.append(
            "[\(endpoint.label)] Mounted at \(mountedAt.path) but archive subpath is not writable")
          await driver.unmount(mountPoint: mountedAt)
          continue
        }
        let resolution = MountedEndpointResolution(
          endpointID: endpoint.id,
          endpointLabel: endpoint.label,
          shareURL: endpoint.shareURL,
          mountRootURL: mountedAt,
          archiveRootURL: archiveURL,
          reusedExistingMount: false
        )
        activeByDestination[destinationID] = resolution
        lastFailedEndpointIDByDestination.removeValue(forKey: destinationID)
        return resolution
      } catch {
        attemptErrors.append("[\(endpoint.label)] \(error.localizedDescription)")
      }
    }

    throw DestinationError.offline(
      "All network share endpoints unavailable for '\(destinationID)': "
        + attemptErrors.joined(separator: "; ")
    )
  }

  private func isMountStillHealthy(_ res: MountedEndpointResolution) async -> Bool {
    guard let url = URL(string: res.shareURL), let host = url.host else {
      return false
    }
    let port = Self.defaultPort(for: url)
    guard
      await reachability.isReachable(host: host, port: port, timeoutSeconds: probeTimeoutSeconds)
    else {
      return false
    }
    let currentMounts = mountTable.activeMounts()
    let allowedFS: Set<String> = ["nfs", "smbfs", "afpfs", "webdav", "cifs"]
    let targetPath = URL(fileURLWithPath: res.mountRootURL.path).standardizedFileURL.path
    return currentMounts.contains { m in
      URL(fileURLWithPath: m.mountPoint).standardizedFileURL.path == targetPath
        && allowedFS.contains(m.filesystemType.lowercased())
    } && FileManager.default.isWritableFile(atPath: res.archiveRootURL.path)
  }

  public static func defaultPort(for url: URL) -> UInt16 {
    if let explicit = url.port, explicit > 0, explicit <= Int(UInt16.max) {
      return UInt16(explicit)
    }
    switch (url.scheme ?? "").lowercased() {
    case "nfs": return 2049
    case "smb", "cifs": return 445
    case "afp": return 548
    default: return 445
    }
  }

  public static func findMatchingSystemMount(url: URL, in mounts: [ActiveSystemMount])
    -> ActiveSystemMount?
  {
    let allowedFS: Set<String> = ["nfs", "smbfs", "afpfs", "webdav", "cifs"]
    let host = (url.host ?? "").lowercased()
    let exportPath = normalizePath(url.path)
    guard !host.isEmpty else { return nil }

    return mounts.first { m in
      guard allowedFS.contains(m.filesystemType.lowercased()) else { return false }
      let src = m.source.lowercased()
      if m.filesystemType.lowercased() == "nfs" {
        // f_mntfromname format: "192.0.2.10:/export/path"
        let parts = m.source.split(separator: ":", maxSplits: 1)
        guard parts.count == 2 else { return false }
        let mHost = parts[0].lowercased()
        let mPath = normalizePath(String(parts[1]))
        return mHost == host && mPath == exportPath
      }
      return src.contains(host) && (exportPath.isEmpty || src.contains(exportPath.lowercased()))
    }
  }

  private static func prepareArchiveRoot(mountURL: URL, subpath: String) -> URL? {
    let trimmed = subpath.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
    let target =
      trimmed.isEmpty ? mountURL : mountURL.appendingPathComponent(trimmed, isDirectory: true)
    let fm = FileManager.default
    var isDir: ObjCBool = false
    if !fm.fileExists(atPath: target.path, isDirectory: &isDir) {
      try? fm.createDirectory(at: target, withIntermediateDirectories: true)
    }
    return fm.isWritableFile(atPath: target.path) ? target : nil
  }

  private static func normalizePath(_ p: String) -> String {
    let trimmed = p.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    return "/" + trimmed
  }

  private static func sanitizeSegment(_ raw: String) -> String {
    let cleaned = raw.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    return cleaned.isEmpty ? "dest" : cleaned
  }
}
