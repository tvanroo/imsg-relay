import Foundation

public enum DestinationKind: String, Codable, Sendable, CaseIterable {
  case immich = "immich"
  case smbNAS = "smb_nas"
  case localVolume = "local_volume"
  case s3Compatible = "s3_compatible"
  case restic = "restic"

  public var displayName: String {
    switch self {
    case .immich: return "Immich Server (Direct API)"
    case .smbNAS: return "Network Share (SMB / NFS)"
    case .localVolume: return "Local / External Volume"
    case .s3Compatible: return "S3 / Backblaze B2"
    case .restic: return "Restic Repository"
    }
  }
}

public struct NetworkShareEndpoint: Codable, Sendable, Equatable, Identifiable {
  public var id: String
  public var label: String
  public var shareURL: String
  public var mountOptions: String

  public init(
    id: String = UUID().uuidString.lowercased(),
    label: String,
    shareURL: String,
    mountOptions: String = ""
  ) {
    self.id = id
    self.label = label
    self.shareURL = shareURL
    self.mountOptions = mountOptions
  }
}

public struct DestinationConfig: Codable, Sendable, Equatable, Identifiable {
  public var id: String
  public var name: String
  public var kind: DestinationKind
  public var enabled: Bool

  // Filesystem / SMB / NFS / Local volume options
  public var rootPath: String
  public var shareEndpoints: [NetworkShareEndpoint]
  public var archiveSubpath: String
  public var autoMountEnabled: Bool
  public var expectedVolumeUUID: String?
  public var requireNetworkFilesystem: Bool
  public var offNASStatusRelativePath: String

  // Immich Direct REST API options
  public var immichEndpoints: [NetworkShareEndpoint]
  public var immichDeviceID: String
  public var immichSyncAlbums: Bool
  public var immichSyncStacks: Bool
  public var immichSyncTags: Bool
  public var immichSyncPeopleAndFaces: Bool
  public var immichTwoWayImportNewAssets: Bool
  public var immichTwoWayFavorites: Bool
  public var immichTwoWayAlbums: Bool
  public var immichTwoWayDatesAndLocations: Bool
  public var immichAllowSelfSignedTLS: Bool

  // S3-compatible options
  public var s3Endpoint: String
  public var s3Bucket: String
  public var s3Region: String
  public var s3Prefix: String
  public var s3ForcePathStyle: Bool

  // Restic options
  public var resticRepo: String
  public var resticBinaryPath: String

  // Keychain account identifier inside com.mac-relay.destinations
  public var keychainAccount: String

  public init(
    id: String = UUID().uuidString.lowercased(),
    name: String,
    kind: DestinationKind,
    enabled: Bool = true,
    rootPath: String = "",
    shareEndpoints: [NetworkShareEndpoint] = [],
    archiveSubpath: String = "",
    autoMountEnabled: Bool = true,
    expectedVolumeUUID: String? = nil,
    requireNetworkFilesystem: Bool = false,
    offNASStatusRelativePath: String = ".mac-relay-backup-status.json",
    immichEndpoints: [NetworkShareEndpoint] = [],
    immichDeviceID: String = "mac-relay",
    immichSyncAlbums: Bool = true,
    immichSyncStacks: Bool = true,
    immichSyncTags: Bool = true,
    immichSyncPeopleAndFaces: Bool = true,
    immichTwoWayImportNewAssets: Bool = false,
    immichTwoWayFavorites: Bool = false,
    immichTwoWayAlbums: Bool = false,
    immichTwoWayDatesAndLocations: Bool = false,
    immichAllowSelfSignedTLS: Bool = false,
    s3Endpoint: String = "",
    s3Bucket: String = "",
    s3Region: String = "us-east-1",
    s3Prefix: String = "mac-relay",
    s3ForcePathStyle: Bool = true,
    resticRepo: String = "",
    resticBinaryPath: String = "/opt/homebrew/bin/restic",
    keychainAccount: String = ""
  ) {
    self.id = id
    self.name = name
    self.kind = kind
    self.enabled = enabled
    self.rootPath = rootPath
    self.shareEndpoints = shareEndpoints
    self.archiveSubpath = archiveSubpath
    self.autoMountEnabled = autoMountEnabled
    self.expectedVolumeUUID = expectedVolumeUUID
    self.requireNetworkFilesystem = requireNetworkFilesystem
    self.offNASStatusRelativePath = offNASStatusRelativePath
    self.immichEndpoints = immichEndpoints
    self.immichDeviceID = immichDeviceID.isEmpty ? "mac-relay" : immichDeviceID
    self.immichSyncAlbums = immichSyncAlbums
    self.immichSyncStacks = immichSyncStacks
    self.immichSyncTags = immichSyncTags
    self.immichSyncPeopleAndFaces = immichSyncPeopleAndFaces
    self.immichTwoWayImportNewAssets = immichTwoWayImportNewAssets
    self.immichTwoWayFavorites = immichTwoWayFavorites
    self.immichTwoWayAlbums = immichTwoWayAlbums
    self.immichTwoWayDatesAndLocations = immichTwoWayDatesAndLocations
    self.immichAllowSelfSignedTLS = immichAllowSelfSignedTLS
    self.s3Endpoint = s3Endpoint
    self.s3Bucket = s3Bucket
    self.s3Region = s3Region
    self.s3Prefix = s3Prefix
    self.s3ForcePathStyle = s3ForcePathStyle
    self.resticRepo = resticRepo
    self.resticBinaryPath = resticBinaryPath
    self.keychainAccount = keychainAccount.isEmpty ? id : keychainAccount
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString.lowercased()
    self.name = try c.decode(String.self, forKey: .name)
    self.kind = try c.decode(DestinationKind.self, forKey: .kind)
    self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    self.rootPath = try c.decodeIfPresent(String.self, forKey: .rootPath) ?? ""
    self.shareEndpoints =
      try c.decodeIfPresent([NetworkShareEndpoint].self, forKey: .shareEndpoints) ?? []
    self.archiveSubpath = try c.decodeIfPresent(String.self, forKey: .archiveSubpath) ?? ""
    self.autoMountEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoMountEnabled) ?? true
    self.expectedVolumeUUID = try c.decodeIfPresent(String.self, forKey: .expectedVolumeUUID)
    self.requireNetworkFilesystem =
      try c.decodeIfPresent(Bool.self, forKey: .requireNetworkFilesystem) ?? false
    self.offNASStatusRelativePath =
      try c.decodeIfPresent(String.self, forKey: .offNASStatusRelativePath)
      ?? ".mac-relay-backup-status.json"
    self.immichEndpoints =
      try c.decodeIfPresent([NetworkShareEndpoint].self, forKey: .immichEndpoints) ?? []
    let devID = try c.decodeIfPresent(String.self, forKey: .immichDeviceID) ?? "mac-relay"
    self.immichDeviceID = devID.isEmpty ? "mac-relay" : devID
    self.immichSyncAlbums = try c.decodeIfPresent(Bool.self, forKey: .immichSyncAlbums) ?? true
    self.immichSyncStacks = try c.decodeIfPresent(Bool.self, forKey: .immichSyncStacks) ?? true
    self.immichSyncTags = try c.decodeIfPresent(Bool.self, forKey: .immichSyncTags) ?? true
    self.immichSyncPeopleAndFaces =
      try c.decodeIfPresent(Bool.self, forKey: .immichSyncPeopleAndFaces) ?? true
    self.immichTwoWayImportNewAssets =
      try c.decodeIfPresent(Bool.self, forKey: .immichTwoWayImportNewAssets) ?? false
    self.immichTwoWayFavorites =
      try c.decodeIfPresent(Bool.self, forKey: .immichTwoWayFavorites) ?? false
    self.immichTwoWayAlbums = try c.decodeIfPresent(Bool.self, forKey: .immichTwoWayAlbums) ?? false
    self.immichTwoWayDatesAndLocations =
      try c.decodeIfPresent(Bool.self, forKey: .immichTwoWayDatesAndLocations) ?? false
    self.immichAllowSelfSignedTLS =
      try c.decodeIfPresent(Bool.self, forKey: .immichAllowSelfSignedTLS) ?? false
    self.s3Endpoint = try c.decodeIfPresent(String.self, forKey: .s3Endpoint) ?? ""
    self.s3Bucket = try c.decodeIfPresent(String.self, forKey: .s3Bucket) ?? ""
    self.s3Region = try c.decodeIfPresent(String.self, forKey: .s3Region) ?? "us-east-1"
    self.s3Prefix = try c.decodeIfPresent(String.self, forKey: .s3Prefix) ?? "mac-relay"
    self.s3ForcePathStyle = try c.decodeIfPresent(Bool.self, forKey: .s3ForcePathStyle) ?? true
    self.resticRepo = try c.decodeIfPresent(String.self, forKey: .resticRepo) ?? ""
    self.resticBinaryPath =
      try c.decodeIfPresent(String.self, forKey: .resticBinaryPath) ?? "/opt/homebrew/bin/restic"
    let rawAcct = try c.decodeIfPresent(String.self, forKey: .keychainAccount) ?? ""
    self.keychainAccount = rawAcct.isEmpty ? self.id : rawAcct
  }
}
