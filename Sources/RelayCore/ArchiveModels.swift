import Foundation

public struct ManifestComponent: Codable, Sendable, Equatable {
  public var role: String
  public var filename: String
  public var byteSize: Int64
  public var sha256: String
  public var uti: String?
  public var originalFilename: String?

  public init(
    role: String,
    filename: String,
    byteSize: Int64,
    sha256: String,
    uti: String? = nil,
    originalFilename: String? = nil
  ) {
    self.role = role
    self.filename = filename
    self.byteSize = byteSize
    self.sha256 = sha256
    self.uti = uti
    self.originalFilename = originalFilename
  }
}

public struct FaceRegion: Codable, Sendable, Equatable, Hashable {
  public var personName: String
  public var personUUID: String?
  /// Normalized center X in [0, 1] from top-left origin.
  public var centerX: Double
  /// Normalized center Y in [0, 1] from top-left origin.
  public var centerY: Double
  /// Normalized bounding box width in [0, 1].
  public var width: Double
  /// Normalized bounding box height in [0, 1].
  public var height: Double

  public init(
    personName: String,
    personUUID: String? = nil,
    centerX: Double,
    centerY: Double,
    width: Double,
    height: Double
  ) {
    self.personName = personName
    self.personUUID = personUUID
    self.centerX = centerX
    self.centerY = centerY
    self.width = width
    self.height = height
  }
}

public struct ArchiveManifest: Codable, Sendable, Equatable {
  public var schemaVersion: Int
  public var assetID: String
  public var revisionName: String
  public var revisionNumber: Int
  public var revisionFingerprint: String
  public var createdAt: Date
  public var effectiveCreationDate: Date
  public var mediaType: String
  public var mediaSubtypes: [String]
  public var caption: String?
  public var title: String?
  public var keywords: [String]
  public var albumNames: [String]
  public var latitude: Double?
  public var longitude: Double?
  public var altitude: Double?
  public var pixelWidth: Int?
  public var pixelHeight: Int?
  public var isFavorite: Bool
  public var faceRegions: [FaceRegion]
  public var metadataEnrichmentStatus: String
  /// Informational only. This field is outside the component hashes and revision fingerprint.
  public var sourceNotice: String?
  public var components: [ManifestComponent]

  public init(
    schemaVersion: Int = 1,
    assetID: String,
    revisionName: String,
    revisionNumber: Int,
    revisionFingerprint: String,
    createdAt: Date = Date(),
    effectiveCreationDate: Date,
    mediaType: String,
    mediaSubtypes: [String] = [],
    caption: String? = nil,
    title: String? = nil,
    keywords: [String] = [],
    albumNames: [String] = [],
    latitude: Double? = nil,
    longitude: Double? = nil,
    altitude: Double? = nil,
    pixelWidth: Int? = nil,
    pixelHeight: Int? = nil,
    isFavorite: Bool = false,
    faceRegions: [FaceRegion] = [],
    metadataEnrichmentStatus: String = "enriched",
    sourceNotice: String? = nil,
    components: [ManifestComponent]
  ) {
    self.schemaVersion = schemaVersion
    self.assetID = assetID
    self.revisionName = revisionName
    self.revisionNumber = revisionNumber
    self.revisionFingerprint = revisionFingerprint
    self.createdAt = createdAt
    self.effectiveCreationDate = effectiveCreationDate
    self.mediaType = mediaType
    self.mediaSubtypes = mediaSubtypes
    self.caption = caption
    self.title = title
    self.keywords = keywords
    self.albumNames = albumNames
    self.latitude = latitude
    self.longitude = longitude
    self.altitude = altitude
    self.pixelWidth = pixelWidth
    self.pixelHeight = pixelHeight
    self.isFavorite = isFavorite
    self.faceRegions = faceRegions
    self.metadataEnrichmentStatus = metadataEnrichmentStatus
    self.sourceNotice = sourceNotice
    self.components = components
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
    self.assetID = try c.decode(String.self, forKey: .assetID)
    self.revisionName = try c.decode(String.self, forKey: .revisionName)
    self.revisionNumber = try c.decode(Int.self, forKey: .revisionNumber)
    self.revisionFingerprint = try c.decode(String.self, forKey: .revisionFingerprint)
    self.createdAt = try c.decode(Date.self, forKey: .createdAt)
    self.effectiveCreationDate = try c.decode(Date.self, forKey: .effectiveCreationDate)
    self.mediaType = try c.decode(String.self, forKey: .mediaType)
    self.mediaSubtypes = try c.decodeIfPresent([String].self, forKey: .mediaSubtypes) ?? []
    self.caption = try c.decodeIfPresent(String.self, forKey: .caption)
    self.title = try c.decodeIfPresent(String.self, forKey: .title)
    self.keywords = try c.decodeIfPresent([String].self, forKey: .keywords) ?? []
    self.albumNames = try c.decodeIfPresent([String].self, forKey: .albumNames) ?? []
    self.latitude = try c.decodeIfPresent(Double.self, forKey: .latitude)
    self.longitude = try c.decodeIfPresent(Double.self, forKey: .longitude)
    self.altitude = try c.decodeIfPresent(Double.self, forKey: .altitude)
    self.pixelWidth = try c.decodeIfPresent(Int.self, forKey: .pixelWidth)
    self.pixelHeight = try c.decodeIfPresent(Int.self, forKey: .pixelHeight)
    self.isFavorite = try c.decodeIfPresent(Bool.self, forKey: .isFavorite) ?? false
    self.faceRegions = try c.decodeIfPresent([FaceRegion].self, forKey: .faceRegions) ?? []
    self.metadataEnrichmentStatus =
      try c.decodeIfPresent(String.self, forKey: .metadataEnrichmentStatus) ?? "enriched"
    self.sourceNotice = try c.decodeIfPresent(String.self, forKey: .sourceNotice)
    self.components = try c.decodeIfPresent([ManifestComponent].self, forKey: .components) ?? []
  }
}

public struct LatestPointer: Codable, Sendable, Equatable {
  public var schemaVersion: Int
  public var assetID: String
  public var currentRevision: String
  public var revisionNumber: Int
  public var revisionFingerprint: String
  public var updatedAt: Date

  public init(
    schemaVersion: Int = 1,
    assetID: String,
    currentRevision: String,
    revisionNumber: Int,
    revisionFingerprint: String,
    updatedAt: Date = Date()
  ) {
    self.schemaVersion = schemaVersion
    self.assetID = assetID
    self.currentRevision = currentRevision
    self.revisionNumber = revisionNumber
    self.revisionFingerprint = revisionFingerprint
    self.updatedAt = updatedAt
  }
}

public struct ArchiveIdentity: Codable, Sendable, Equatable {
  public var schemaVersion: Int
  public var archiveID: String
  public var createdAt: Date
  public var generator: String

  public init(
    schemaVersion: Int = 1,
    archiveID: String = UUID().uuidString.lowercased(),
    createdAt: Date = Date(),
    generator: String = "Mac Relay"
  ) {
    self.schemaVersion = schemaVersion
    self.archiveID = archiveID
    self.createdAt = createdAt
    self.generator = generator
  }
}

public struct StagedComponent: Codable, Sendable, Equatable {
  public let role: String
  public let filename: String
  public let byteSize: Int64
  public let sha256: String
  public let uti: String?
  public let originalFilename: String?

  public init(
    role: String,
    filename: String,
    byteSize: Int64,
    sha256: String,
    uti: String? = nil,
    originalFilename: String? = nil
  ) {
    self.role = role
    self.filename = filename
    self.byteSize = byteSize
    self.sha256 = sha256
    self.uti = uti
    self.originalFilename = originalFilename
  }
}

public struct StagedRevision: Sendable, Equatable {
  public let assetID: String
  public let revisionName: String
  public let revisionNumber: Int
  public let fingerprint: String
  public let directoryURL: URL
  public let filenames: [String]
  public let manifest: ArchiveManifest?

  public init(
    assetID: String,
    revisionName: String,
    revisionNumber: Int,
    fingerprint: String,
    directoryURL: URL,
    filenames: [String],
    manifest: ArchiveManifest? = nil
  ) {
    self.assetID = assetID
    self.revisionName = revisionName
    self.revisionNumber = revisionNumber
    self.fingerprint = fingerprint
    self.directoryURL = directoryURL
    self.filenames = filenames
    self.manifest = manifest
  }
}

public enum PublishOutcome: Sendable, Equatable {
  case published(revisionName: String, verifiedAt: Date)
  case alreadyPresentIdentical(revisionName: String)
  case conflict(existingPath: String, reason: String)
}

public struct DestinationHealth: Sendable, Equatable {
  public let isReachable: Bool
  public let isWritable: Bool
  public let filesystemType: String?
  public let volumeUUID: String?
  public let detail: String

  public init(
    isReachable: Bool,
    isWritable: Bool,
    filesystemType: String? = nil,
    volumeUUID: String? = nil,
    detail: String
  ) {
    self.isReachable = isReachable
    self.isWritable = isWritable
    self.filesystemType = filesystemType
    self.volumeUUID = volumeUUID
    self.detail = detail
  }
}

public struct RevisionVerificationResult: Sendable, Equatable {
  public let verified: Bool
  public let revisionFingerprint: String?
  public let verifiedFiles: [String]
  public let mismatchReason: String?

  public init(
    verified: Bool,
    revisionFingerprint: String? = nil,
    verifiedFiles: [String] = [],
    mismatchReason: String? = nil
  ) {
    self.verified = verified
    self.revisionFingerprint = revisionFingerprint
    self.verifiedFiles = verifiedFiles
    self.mismatchReason = mismatchReason
  }
}

public struct OffNASBackupMarker: Codable, Sendable, Equatable {
  public var version: Int
  public var completedAt: Date
  public var tool: String
  public var snapshotID: String
  public var target: String
  public var verified: Bool
  public var bytesBackedUp: Int64?
  public var notes: String?

  public init(
    version: Int = 1,
    completedAt: Date,
    tool: String,
    snapshotID: String,
    target: String,
    verified: Bool,
    bytesBackedUp: Int64? = nil,
    notes: String? = nil
  ) {
    self.version = version
    self.completedAt = completedAt
    self.tool = tool
    self.snapshotID = snapshotID
    self.target = target
    self.verified = verified
    self.bytesBackedUp = bytesBackedUp
    self.notes = notes
  }
}

public enum OffNASBackupState: String, Codable, Sendable, Equatable {
  case ok
  case stale
  case unverified
  case missing
  case parseError = "parse_error"
}

public struct OffNASBackupStatus: Codable, Sendable, Equatable {
  public let state: OffNASBackupState
  public let lastCompletedAt: Date?
  public let tool: String?
  public let snapshotID: String?
  public let target: String?
  public let ageHours: Double?
  public let detail: String

  public init(
    state: OffNASBackupState,
    lastCompletedAt: Date? = nil,
    tool: String? = nil,
    snapshotID: String? = nil,
    target: String? = nil,
    ageHours: Double? = nil,
    detail: String
  ) {
    self.state = state
    self.lastCompletedAt = lastCompletedAt
    self.tool = tool
    self.snapshotID = snapshotID
    self.target = target
    self.ageHours = ageHours
    self.detail = detail
  }
}
