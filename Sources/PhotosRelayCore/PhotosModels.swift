import Foundation
import RelayCore

public enum PhotosAuthorizationState: String, Codable, Sendable, Equatable {
  case notDetermined = "not_determined"
  case authorized
  case limited
  case denied
  case restricted

  public var canReadAssets: Bool {
    self == .authorized || self == .limited
  }
}

public enum MetadataEnrichmentStatus: Codable, Sendable, Equatable {
  case enriched
  case databaseUnavailable(reason: String)
  case schemaUnsupported(details: String)
  case notRequested

  public var label: String {
    switch self {
    case .enriched: return "enriched"
    case .databaseUnavailable(let r): return "database_unavailable:\(r)"
    case .schemaUnsupported(let d): return "schema_unsupported:\(d)"
    case .notRequested: return "not_requested"
    }
  }
}

public enum PhotosAssetStatus: String, Codable, Sendable, Equatable, CaseIterable {
  case discovered
  case pending
  case verified
  case excluded
  case conflict
  case sourceDeletedRetained = "source_deleted_retained"
}

public enum PendingReason: String, Codable, Sendable, Equatable {
  case notYetExported = "not_yet_exported"
  case cloudOriginalMissing = "cloud_original_missing"
  case cloudDeferredDiskHeadroom = "cloud_deferred_disk_headroom"
  case destinationOffline = "destination_offline"
  case diskFull = "disk_full"
  case transientError = "transient_error"
  case metadataReadDegraded = "metadata_read_degraded"
}

public enum PhotosResourceKind: String, Codable, Sendable, Equatable {
  case originalPhoto = "original_photo"
  case originalVideo = "original_video"
  case pairedLiveVideo = "paired_live_video"
  case alternateRawOrJpeg = "alternate_raw_or_jpeg"
  case editedFullSizePhoto = "edited_full_size_photo"
  case editedFullSizeVideo = "edited_full_size_video"
  case editedFullSizePairedVideo = "edited_full_size_paired_video"
  case adjustmentData = "adjustment_data"
  case other = "other"
}

public struct PhotosResourceDescriptor: Codable, Sendable, Equatable {
  public let resourceID: String
  public let kind: PhotosResourceKind
  public let archivedFilename: String
  public let originalFilename: String
  public let uti: String
  public let isLocallyAvailable: Bool
  public let estimatedByteSize: Int64?

  public init(
    resourceID: String = UUID().uuidString.lowercased(),
    kind: PhotosResourceKind,
    archivedFilename: String,
    originalFilename: String,
    uti: String,
    isLocallyAvailable: Bool = true,
    estimatedByteSize: Int64? = nil
  ) {
    self.resourceID = resourceID
    self.kind = kind
    self.archivedFilename = archivedFilename
    self.originalFilename = originalFilename
    self.uti = uti
    self.isLocallyAvailable = isLocallyAvailable
    self.estimatedByteSize = estimatedByteSize
  }
}

public struct PhotosAssetDescriptor: Codable, Sendable, Equatable {
  public let localIdentifier: String
  public let uuidKey: String
  public let shortID: String
  public let creationDate: Date
  public let modificationDate: Date
  public let mediaType: String
  public let mediaSubtypes: [String]
  public let isFavorite: Bool
  public let isHidden: Bool
  public let isTrashed: Bool
  public let latitude: Double?
  public let longitude: Double?
  public let altitude: Double?
  public let pixelWidth: Int?
  public let pixelHeight: Int?
  public let albumNames: [String]
  public var caption: String?
  public var title: String?
  public var keywords: [String]
  public var faceRegions: [FaceRegion]
  public var searchTokens: [String]
  public var metadataEnrichmentStatus: MetadataEnrichmentStatus
  public let resources: [PhotosResourceDescriptor]

  public init(
    localIdentifier: String,
    creationDate: Date,
    modificationDate: Date? = nil,
    mediaType: String,
    mediaSubtypes: [String] = [],
    isFavorite: Bool = false,
    isHidden: Bool = false,
    isTrashed: Bool = false,
    latitude: Double? = nil,
    longitude: Double? = nil,
    altitude: Double? = nil,
    pixelWidth: Int? = nil,
    pixelHeight: Int? = nil,
    albumNames: [String] = [],
    caption: String? = nil,
    title: String? = nil,
    keywords: [String] = [],
    faceRegions: [FaceRegion] = [],
    searchTokens: [String] = [],
    metadataEnrichmentStatus: MetadataEnrichmentStatus = .enriched,
    resources: [PhotosResourceDescriptor]
  ) {
    self.localIdentifier = localIdentifier
    let uuidPart = localIdentifier.split(separator: "/").first.map(String.init) ?? localIdentifier
    self.uuidKey = uuidPart.uppercased()
    self.shortID = Self.makeShortID(localIdentifier: localIdentifier)
    self.creationDate = creationDate
    self.modificationDate = modificationDate ?? creationDate
    self.mediaType = mediaType
    self.mediaSubtypes = mediaSubtypes
    self.isFavorite = isFavorite
    self.isHidden = isHidden
    self.isTrashed = isTrashed
    self.latitude = latitude
    self.longitude = longitude
    self.altitude = altitude
    self.pixelWidth = pixelWidth
    self.pixelHeight = pixelHeight
    self.albumNames = albumNames
    self.caption = caption
    self.title = title
    self.keywords = keywords
    self.faceRegions = faceRegions
    self.searchTokens = searchTokens
    self.metadataEnrichmentStatus = metadataEnrichmentStatus
    self.resources = resources
  }

  public var isFullyLocallyAvailable: Bool {
    !resources.isEmpty && resources.allSatisfy(\.isLocallyAvailable)
  }

  public var hasCloudOnlyResources: Bool {
    resources.contains { !$0.isLocallyAvailable }
  }

  public var estimatedCloudDownloadBytes: Int64 {
    resources
      .filter { !$0.isLocallyAvailable }
      .reduce(0) { $0 + max(0, $1.estimatedByteSize ?? 0) }
  }

  public static func makeShortID(localIdentifier: String) -> String {
    let rawPrefix = localIdentifier.split(separator: "/").first.map(String.init) ?? localIdentifier
    let cleaned = rawPrefix.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    if cleaned.count >= 8 {
      return String(cleaned.prefix(12)).lowercased()
    }
    return String(DigestUtils.sha256Hex(string: localIdentifier).prefix(12))
  }

  public var relativeArchiveDirectory: String {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
    let comps = cal.dateComponents([.year, .month, .day], from: creationDate)
    let year = String(format: "%04d", comps.year ?? 1970)
    let month = String(format: "%02d", comps.month ?? 1)
    let day = String(format: "%02d", comps.day ?? 1)
    return "\(year)/\(month)/\(year)-\(month)-\(day)_\(shortID)"
  }
}

public enum PhotosExtractionError: Error, LocalizedError, Sendable, Equatable {
  case permissionDenied
  case cloudOriginalMissing(missingComponents: [String])
  case exportFailed(String)

  public var errorDescription: String? {
    switch self {
    case .permissionDenied:
      return "Apple Photos library access is denied or restricted."
    case .cloudOriginalMissing(let components):
      return "Cloud-only missing component(s): \(components.joined(separator: ", "))"
    case .exportFailed(let detail):
      return "Photo resource export failed: \(detail)"
    }
  }
}
