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

    func validate(_ access: CloudDirectAccess?) throws {
      guard let access else { return }
      try access.validate()
      guard !remoteSources.isEmpty, access.sources.isSubset(of: remoteSources),
        !access.preview || policy?.photoPreviewAllowed == true
      else {
        throw CloudBridgeError.invalidPolicy("Direct pairing exceeds this Mac’s permissions.")
      }
    }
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
    let directCeiling: Set<MCPSource>?

    func grant(on device: MockBoundDevice, id: String, expires: Date) -> CloudAuthorizedGrant? {
      let requested = (directCeiling ?? request.requestedSources).intersection(device.remoteSources)
      guard !requested.isEmpty else { return nil }
      let sources = request.requestedSources.intersection(requested).filter { !$0.isExpanded }
      return CloudAuthorizedGrant(
        grantId: id, clientId: request.clientId, clientName: "Mock AI Client",
        deviceId: deviceId, sources: sources,
        allowsPhotoPreview: request.requestsPhotoPreview
          && device.policy?.photoPreviewAllowed == true
          && !sources.isDisjoint(with: [.photos, .immich]),
        expiresAt: expires, requestedSources: requested,
        requestedContentSources: device.remoteContentSources.intersection(requested),
        pendingApproval: directCeiling == nil && requested.contains(where: \.isExpanded))
    }
  }
}
