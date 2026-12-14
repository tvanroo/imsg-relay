import Foundation

#if canImport(Darwin)
  import Darwin
#endif

public struct VolumeSpaceSnapshot: Sendable, Equatable {
  public let totalBytes: Int64
  public let rawAvailableBytes: Int64
  public let opportunisticAvailableBytes: Int64
  public let importantAvailableBytes: Int64

  public init(
    totalBytes: Int64,
    rawAvailableBytes: Int64,
    opportunisticAvailableBytes: Int64,
    importantAvailableBytes: Int64
  ) {
    self.totalBytes = max(0, totalBytes)
    self.rawAvailableBytes = max(0, rawAvailableBytes)
    self.opportunisticAvailableBytes = max(0, opportunisticAvailableBytes)
    self.importantAvailableBytes = max(0, importantAvailableBytes)
  }

  /// Never lets APFS purgeable caches mask shrinking raw disk space.
  public var effectiveCloudFreeBytes: Int64 {
    min(rawAvailableBytes, opportunisticAvailableBytes)
  }
}

public protocol VolumeSpaceProviding: Sendable {
  func snapshot(for url: URL) throws -> VolumeSpaceSnapshot
}

public struct SystemVolumeSpaceProvider: VolumeSpaceProviding {
  public init() {}

  public func snapshot(for url: URL) throws -> VolumeSpaceSnapshot {
    let targetDir =
      FileManager.default.fileExists(atPath: url.path)
      ? url : url.deletingLastPathComponent()
    let values = try targetDir.resourceValues(forKeys: [
      .volumeTotalCapacityKey,
      .volumeAvailableCapacityKey,
      .volumeAvailableCapacityForOpportunisticUsageKey,
      .volumeAvailableCapacityForImportantUsageKey,
    ])
    let raw = Int64(values.volumeAvailableCapacity ?? 0)
    let opp = values.volumeAvailableCapacityForOpportunisticUsage ?? raw
    let imp = values.volumeAvailableCapacityForImportantUsage ?? raw
    let total = Int64(values.volumeTotalCapacity ?? 0)
    return VolumeSpaceSnapshot(
      totalBytes: total,
      rawAvailableBytes: raw,
      opportunisticAvailableBytes: opp,
      importantAvailableBytes: imp
    )
  }
}

public protocol PurgeableSpaceReclaiming: Sendable {
  func nudgeReclamation(targetBytes: Int64) async
}

/// Nudges macOS APFS/CacheDelete to reclaim purgeable originals via a brief zero-write `F_PREALLOCATE` extent hint.
public struct APFSPurgeableSpaceReclaimer: PurgeableSpaceReclaiming {
  public init() {}

  public func nudgeReclamation(targetBytes: Int64) async {
    #if canImport(Darwin)
      let clamped = max(16 * 1024 * 1024, min(targetBytes, 2 * 1024 * 1024 * 1024))
      let tmpPath =
        URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("macrelay-reclaim-\(UUID().uuidString).tmp").path
      let fd = open(tmpPath, O_RDWR | O_CREAT | O_EXCL, 0o600)
      guard fd >= 0 else { return }
      defer {
        close(fd)
        unlink(tmpPath)
      }
      var store = fstore_t(
        fst_flags: UInt32(F_ALLOCATECONTIG | F_ALLOCATEALL),
        fst_posmode: F_PEOFPOSMODE,
        fst_offset: 0,
        fst_length: off_t(clamped),
        fst_bytesalloc: 0
      )
      if fcntl(fd, F_PREALLOCATE, &store) == -1 {
        store.fst_flags = UInt32(F_ALLOCATEALL)
        _ = fcntl(fd, F_PREALLOCATE, &store)
      }
    #endif
  }
}

public enum CloudDownloadDecision: Sendable, Equatable {
  case allowLocalOnly
  case allowCloudDownload
  case deferDiskHeadroom(reason: String)
}

public actor PhotosCloudDownloadGovernor {
  public static let gib: Int64 = 1024 * 1024 * 1024
  public static let defaultBurstBudgetBytes: Int64 = 4 * gib
  public static let defaultHysteresisBytes: Int64 = 5 * gib
  public static let defaultMinOversizedThresholdBytes: Int64 = 256 * 1024 * 1024

  private let volumeURL: URL
  private let spaceProvider: any VolumeSpaceProviding
  private let reclaimer: any PurgeableSpaceReclaiming
  private let burstBudgetBytes: Int64
  private let hysteresisBytes: Int64

  public private(set) var isThrottledToLocalOnly = false
  public private(set) var cloudBytesDownloadedInBurst: Int64 = 0
  public private(set) var lastObservedSnapshot: VolumeSpaceSnapshot?

  public init(
    volumeURL: URL = URL(fileURLWithPath: "/"),
    spaceProvider: any VolumeSpaceProviding = SystemVolumeSpaceProvider(),
    reclaimer: any PurgeableSpaceReclaiming = APFSPurgeableSpaceReclaimer(),
    burstBudgetBytes: Int64 = PhotosCloudDownloadGovernor.defaultBurstBudgetBytes,
    hysteresisBytes: Int64 = PhotosCloudDownloadGovernor.defaultHysteresisBytes
  ) {
    self.volumeURL = volumeURL
    self.spaceProvider = spaceProvider
    self.reclaimer = reclaimer
    self.burstBudgetBytes = max(1024 * 1024, burstBudgetBytes)
    self.hysteresisBytes = max(1024 * 1024, hysteresisBytes)
  }

  /// Option 2: Always prioritize already-local assets first, then smallest cloud-only assets.
  public static func prioritizeCandidates(_ assets: [PhotosAssetDescriptor])
    -> [PhotosAssetDescriptor]
  {
    var localAssets: [PhotosAssetDescriptor] = []
    var cloudAssets: [PhotosAssetDescriptor] = []
    localAssets.reserveCapacity(assets.count)
    for asset in assets {
      if asset.isFullyLocallyAvailable {
        localAssets.append(asset)
      } else {
        cloudAssets.append(asset)
      }
    }
    cloudAssets.sort { lhs, rhs in
      let lSize = lhs.estimatedCloudDownloadBytes
      let rSize = rhs.estimatedCloudDownloadBytes
      let lKey = lSize > 0 ? lSize : (Int64.max / 2)
      let rKey = rSize > 0 ? rSize : (Int64.max / 2)
      if lKey != rKey {
        return lKey < rKey
      }
      return lhs.creationDate < rhs.creationDate
    }
    return localAssets + cloudAssets
  }

  /// Option 1: Scales disk floor from 15 GiB up to 50 GiB based on drive capacity.
  public static func adaptiveFloorBytes(
    for snapshot: VolumeSpaceSnapshot,
    configuredMinFreeBytes: Int64
  ) -> Int64 {
    let baseConfigured = max(1024 * 1024, configuredMinFreeBytes)
    guard snapshot.totalBytes > 0 else { return baseConfigured }
    if snapshot.totalBytes < 150 * gib {
      let scaled = max(baseConfigured, snapshot.totalBytes / 5)
      return min(50 * gib, scaled)
    }
    let tenPercent = snapshot.totalBytes / 10
    let scaled = min(50 * gib, max(15 * gib, tenPercent))
    return max(baseConfigured, scaled)
  }

  public func evaluateCloudAsset(
    _ asset: PhotosAssetDescriptor,
    configuredMinFreeBytes: Int64
  ) async -> CloudDownloadDecision {
    guard asset.hasCloudOnlyResources else {
      return .allowLocalOnly
    }
    guard let snapshot = try? spaceProvider.snapshot(for: volumeURL) else {
      return .allowCloudDownload
    }
    lastObservedSnapshot = snapshot

    let floor = Self.adaptiveFloorBytes(
      for: snapshot, configuredMinFreeBytes: configuredMinFreeBytes)
    let recoveryMargin = min(hysteresisBytes, max(1024 * 1024, floor / 5))
    let freeBytes = snapshot.effectiveCloudFreeBytes

    if isThrottledToLocalOnly {
      if freeBytes >= floor + recoveryMargin {
        isThrottledToLocalOnly = false
      } else {
        return .deferDiskHeadroom(reason: Self.formatHeadroomReason(free: freeBytes, floor: floor))
      }
    } else if freeBytes < floor {
      isThrottledToLocalOnly = true
      await reclaimer.nudgeReclamation(targetBytes: recoveryMargin)
      if let refreshed = try? spaceProvider.snapshot(for: volumeURL) {
        lastObservedSnapshot = refreshed
        if refreshed.effectiveCloudFreeBytes >= floor + recoveryMargin {
          isThrottledToLocalOnly = false
        } else {
          return .deferDiskHeadroom(
            reason: Self.formatHeadroomReason(free: refreshed.effectiveCloudFreeBytes, floor: floor)
          )
        }
      } else {
        return .deferDiskHeadroom(reason: Self.formatHeadroomReason(free: freeBytes, floor: floor))
      }
    }

    let safeHeadroom = max(0, freeBytes - floor)
    let singleAssetCap = max(Self.defaultMinOversizedThresholdBytes, safeHeadroom / 2)
    let estimatedCloud = asset.estimatedCloudDownloadBytes
    if estimatedCloud > 0 && estimatedCloud > singleAssetCap {
      let estGiB = String(format: "%.1f GiB", Double(estimatedCloud) / Double(Self.gib))
      let capGiB = String(format: "%.1f GiB", Double(singleAssetCap) / Double(Self.gib))
      return .deferDiskHeadroom(
        reason: "Cloud asset (\(estGiB)) exceeds safe headroom limit (\(capGiB)); deferred."
      )
    }

    return .allowCloudDownload
  }

  /// Option 3: Caps net cloud download bursts and nudges APFS purgeable reclamation between bursts.
  public func recordCloudDownload(bytes: Int64, configuredMinFreeBytes: Int64) async {
    guard bytes > 0 else { return }
    cloudBytesDownloadedInBurst += bytes
    guard let snapshot = try? spaceProvider.snapshot(for: volumeURL) else { return }
    lastObservedSnapshot = snapshot

    let floor = Self.adaptiveFloorBytes(
      for: snapshot, configuredMinFreeBytes: configuredMinFreeBytes)
    let recoveryMargin = min(hysteresisBytes, max(1024 * 1024, floor / 5))
    let nearFloor = snapshot.effectiveCloudFreeBytes < (floor + recoveryMargin)

    if cloudBytesDownloadedInBurst >= burstBudgetBytes || nearFloor {
      let target = max(cloudBytesDownloadedInBurst / 2, 512 * 1024 * 1024)
      cloudBytesDownloadedInBurst = 0
      await reclaimer.nudgeReclamation(targetBytes: target)
      if let refreshed = try? spaceProvider.snapshot(for: volumeURL) {
        lastObservedSnapshot = refreshed
        if refreshed.effectiveCloudFreeBytes < floor {
          isThrottledToLocalOnly = true
        }
      }
    }
  }

  private static func formatHeadroomReason(free: Int64, floor: Int64) -> String {
    let freeGiB = String(format: "%.1f GiB", Double(free) / Double(gib))
    let floorGiB = String(format: "%.1f GiB", Double(floor) / Double(gib))
    return
      "Free disk headroom (\(freeGiB)) below adaptive cloud floor (\(floorGiB)); local-only mode active."
  }
}
