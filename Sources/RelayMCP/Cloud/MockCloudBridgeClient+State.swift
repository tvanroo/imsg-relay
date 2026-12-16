import CryptoKit
import Foundation
import RelayCore
import RelayReadModel

extension MockCloudBridgeClient {
  struct MockBoundDevice {
    var deviceId: String
    var slot: Int
    var publicKey: Curve25519.Signing.PublicKey
    var lastSeen: Date
    var remoteSources: Set<MCPSource>
    var policy: CloudDevicePolicy?
    var remoteContentSources: Set<MCPSource> { policy?.remoteContentSources ?? [] }
    var catalogRevision: Int { policy?.catalogRevision ?? MCPCatalogRevision.legacy.rawValue }
  }

  struct MockPendingChallenge {
    let challengeId: String
    let ticket: String
    let matchCode: String
    let deviceId: String
    let publicKey: Curve25519.Signing.PublicKey
    let expiresAt: Date
  }

  struct MockPendingPairing {
    let request: CloudPairingRequest
    let deviceId: String
  }
}
