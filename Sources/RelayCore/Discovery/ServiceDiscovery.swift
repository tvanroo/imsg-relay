import Foundation

public enum DiscoveredServiceType: String, Codable, Sendable, CaseIterable, Equatable, Hashable {
  case immich = "immich"
  case smbShare = "smb_share"
  case nfsShare = "nfs_share"
  case s3Compatible = "s3_compatible"

  public var displayName: String {
    switch self {
    case .immich: return "Immich Server"
    case .smbShare: return "SMB File Share"
    case .nfsShare: return "NFS Export Host"
    case .s3Compatible: return "S3 / MinIO Object Store"
    }
  }

  public var shortTag: String {
    switch self {
    case .immich: return "Immich"
    case .smbShare: return "SMB"
    case .nfsShare: return "NFS"
    case .s3Compatible: return "S3 / MinIO"
    }
  }

  public var defaultDestinationKind: DestinationKind {
    switch self {
    case .immich: return .immich
    case .smbShare, .nfsShare: return .smbNAS
    case .s3Compatible: return .s3Compatible
    }
  }

  public var systemImageName: String {
    switch self {
    case .immich: return "photo.stack.fill"
    case .smbShare, .nfsShare: return "externaldrive.connected.to.line.below.fill"
    case .s3Compatible: return "cloud.fill"
    }
  }
}

public enum DiscoveryOrigin: String, Codable, Sendable, Equatable, Hashable {
  case bonjour = "bonjour"
  case lanScan = "lan_scan"
  case tailscale = "tailscale"
  case manualProbe = "manual_probe"

  public var badgeText: String {
    switch self {
    case .bonjour: return "Bonjour"
    case .lanScan: return "LAN"
    case .tailscale: return "Tailscale"
    case .manualProbe: return "Direct"
    }
  }

  public var sortRank: Int {
    switch self {
    case .lanScan: return 0
    case .bonjour: return 1
    case .tailscale: return 2
    case .manualProbe: return 3
    }
  }
}

public struct DiscoveredService: Identifiable, Codable, Sendable, Equatable, Hashable {
  public let id: String
  public let serviceType: DiscoveredServiceType
  public let displayName: String
  public let canonicalURL: String
  public let host: String
  public let port: Int?
  public let scheme: String?
  public let version: String?
  public let origin: DiscoveryOrigin
  public let suggestedLabel: String
  public let metadata: [String: String]

  public init(
    serviceType: DiscoveredServiceType,
    displayName: String,
    canonicalURL: String,
    host: String,
    port: Int? = nil,
    scheme: String? = nil,
    version: String? = nil,
    origin: DiscoveryOrigin,
    suggestedLabel: String,
    metadata: [String: String] = [:]
  ) {
    self.id = "\(serviceType.rawValue)|\(canonicalURL.lowercased())"
    self.serviceType = serviceType
    self.displayName = displayName
    self.canonicalURL = canonicalURL
    self.host = host
    self.port = port
    self.scheme = scheme
    self.version = version
    self.origin = origin
    self.suggestedLabel = suggestedLabel
    self.metadata = metadata
  }
}

public struct DiscoveryHostCandidate: Sendable, Hashable {
  public let host: String
  public let origin: DiscoveryOrigin
  public let suggestedLabel: String
  public let advertisedPort: Int?
  public let bonjourServiceType: String?
  public let friendlyName: String?

  public init(
    host: String,
    origin: DiscoveryOrigin,
    suggestedLabel: String,
    advertisedPort: Int? = nil,
    bonjourServiceType: String? = nil,
    friendlyName: String? = nil
  ) {
    self.host = host
    self.origin = origin
    self.suggestedLabel = suggestedLabel
    self.advertisedPort = advertisedPort
    self.bonjourServiceType = bonjourServiceType
    self.friendlyName = friendlyName
  }
}

/// Pluggable protocol for discovering services on LAN, Bonjour, or Tailscale.
/// Future sources/destinations (Paperless-ngx, Nextcloud, WebDAV, CalDAV, etc.) implement
/// this protocol and register with `ServiceDiscoveryEngine`.
public protocol ServiceDiscoveryProvider: Sendable {
  var serviceType: DiscoveredServiceType { get }
  var bonjourTypes: [String] { get }
  var primaryPorts: [Int] { get }
  var extendedPorts: [Int] { get }

  func probe(
    host: DiscoveryHostCandidate,
    openPorts: [Int],
    transport: any HTTPTransport,
    httpTimeout: TimeInterval
  ) async -> [DiscoveredService]
}

public struct DiscoveryScanOptions: Sendable, Equatable {
  public var serviceTypes: Set<DiscoveredServiceType>
  public var includeBonjour: Bool
  public var includeLANSubnet: Bool
  public var includeTailscale: Bool
  public var includeExtendedPorts: Bool
  public var tcpTimeoutSeconds: TimeInterval
  public var httpTimeoutSeconds: TimeInterval
  public var maxConcurrency: Int

  public init(
    serviceTypes: Set<DiscoveredServiceType> = Set(DiscoveredServiceType.allCases),
    includeBonjour: Bool = true,
    includeLANSubnet: Bool = true,
    includeTailscale: Bool = true,
    includeExtendedPorts: Bool = false,
    tcpTimeoutSeconds: TimeInterval = 0.35,
    httpTimeoutSeconds: TimeInterval = 1.8,
    maxConcurrency: Int = 64
  ) {
    self.serviceTypes = serviceTypes
    self.includeBonjour = includeBonjour
    self.includeLANSubnet = includeLANSubnet
    self.includeTailscale = includeTailscale
    self.includeExtendedPorts = includeExtendedPorts
    self.tcpTimeoutSeconds = max(0.15, tcpTimeoutSeconds)
    self.httpTimeoutSeconds = max(0.5, httpTimeoutSeconds)
    self.maxConcurrency = max(1, maxConcurrency)
  }
}

public struct DiscoveryScanResult: Codable, Sendable, Equatable {
  public let services: [DiscoveredService]
  public let scannedLANHosts: Int
  public let scannedTailscalePeers: Int
  public let bonjourCandidates: Int
  public let durationSeconds: Double
  public let notes: [String]

  public init(
    services: [DiscoveredService],
    scannedLANHosts: Int,
    scannedTailscalePeers: Int,
    bonjourCandidates: Int,
    durationSeconds: Double,
    notes: [String] = []
  ) {
    self.services = services
    self.scannedLANHosts = scannedLANHosts
    self.scannedTailscalePeers = scannedTailscalePeers
    self.bonjourCandidates = bonjourCandidates
    self.durationSeconds = durationSeconds
    self.notes = notes
  }
}
