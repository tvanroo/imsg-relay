import Foundation

public protocol ImmichCredentialProviding: Sendable {
  func loadAPIKey(account: String) throws -> String
}

public struct KeychainImmichCredentialProvider: ImmichCredentialProviding {
  public let service: String

  public init(service: String = RelayCorePaths.destinationsKeychainService) {
    self.service = service
  }

  public func loadAPIKey(account: String) throws -> String {
    guard let data = try DestinationSecretStore(service: service).loadSecret(account: account),
      let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(
        in: .whitespacesAndNewlines),
      !raw.isEmpty
    else {
      throw DestinationError.invalidConfiguration(
        "Missing Immich API Key in Keychain for service '\(service)', account '\(account)'."
      )
    }
    return raw
  }
}

public struct StaticImmichCredentialProvider: ImmichCredentialProviding {
  private let apiKey: String

  public init(_ apiKey: String) {
    self.apiKey = apiKey
  }

  public func loadAPIKey(account: String) throws -> String {
    apiKey
  }
}

// MARK: - Immich REST API DTOs

public struct ImmichSyncFeatureFlags: Codable, Sendable, Equatable {
  public var deviceID: String
  public var syncAlbums: Bool
  public var syncStacks: Bool
  public var syncTags: Bool
  public var syncPeopleAndFaces: Bool

  public init(
    deviceID: String = "mac-relay",
    syncAlbums: Bool = true,
    syncStacks: Bool = true,
    syncTags: Bool = true,
    syncPeopleAndFaces: Bool = true
  ) {
    self.deviceID = deviceID.isEmpty ? "mac-relay" : deviceID
    self.syncAlbums = syncAlbums
    self.syncStacks = syncStacks
    self.syncTags = syncTags
    self.syncPeopleAndFaces = syncPeopleAndFaces
  }
}

public struct ImmichIndexedAsset: Codable, Sendable, Equatable {
  public var assetID: String
  public var relativeAssetDir: String
  public var immichAssetID: String
  public var immichCompanionIDs: [String]
  public var primarySHA1Base64: String?
  public var revisionName: String
  public var revisionNumber: Int
  public var revisionFingerprint: String
  public var manifest: ArchiveManifest?
  public var updatedAt: Date

  public init(
    assetID: String,
    relativeAssetDir: String,
    immichAssetID: String,
    immichCompanionIDs: [String] = [],
    primarySHA1Base64: String? = nil,
    revisionName: String,
    revisionNumber: Int,
    revisionFingerprint: String,
    manifest: ArchiveManifest? = nil,
    updatedAt: Date = Date()
  ) {
    self.assetID = assetID
    self.relativeAssetDir = relativeAssetDir
    self.immichAssetID = immichAssetID
    self.immichCompanionIDs = immichCompanionIDs
    self.primarySHA1Base64 = primarySHA1Base64
    self.revisionName = revisionName
    self.revisionNumber = revisionNumber
    self.revisionFingerprint = revisionFingerprint
    self.manifest = manifest
    self.updatedAt = updatedAt
  }
}

public struct ImmichRemoteExif: Codable, Sendable, Equatable {
  public let description: String?
  public let latitude: Double?
  public let longitude: Double?
  public let dateTimeOriginal: String?
  public let exifImageWidth: Int?
  public let exifImageHeight: Int?
}

public struct ImmichRemoteAsset: Codable, Sendable, Equatable {
  public let id: String
  public let deviceAssetId: String?
  public let originalFileName: String?
  public let checksum: String?
  public let fileCreatedAt: String?
  public let fileModifiedAt: String?
  public let updatedAt: String?
  public let isFavorite: Bool?
  public let isTrashed: Bool?
  public let type: String?
  public let exifInfo: ImmichRemoteExif?
}

public struct ImmichRemoteAlbum: Codable, Sendable, Equatable {
  public let id: String
  public let albumName: String
  public let assetCount: Int?
  public let assets: [ImmichRemoteAsset]?
}

public struct ImmichRemoteTag: Codable, Sendable, Equatable {
  public let id: String
  public let name: String?
  public let value: String?
}

public struct ImmichRemotePerson: Codable, Sendable, Equatable {
  public let id: String
  public let name: String
}

public struct ImmichRemoteFace: Codable, Sendable, Equatable {
  public let id: String
  public let boundingBoxX1: Int
  public let boundingBoxY1: Int
  public let boundingBoxX2: Int
  public let boundingBoxY2: Int
  public let imageWidth: Int
  public let imageHeight: Int
  public let person: ImmichRemotePerson?
}
