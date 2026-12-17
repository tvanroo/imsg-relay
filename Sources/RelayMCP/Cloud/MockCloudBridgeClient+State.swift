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

    func request(
      requestId: String, clientId: String, digits: String, access: CloudDirectAccess?,
      expiresAt: Date, oneTime: Bool
    ) -> CloudPairingRequest {
      let legacy = access == nil ? digits : "mock-01\(digits.prefix(2))-\(digits.suffix(4))"
      return CloudPairingRequest(
        requestId: requestId,
        pairCode: oneTime ? "mrx1-mock-01\(digits.prefix(2))-\(digits.suffix(4))" : legacy,
        clientId: clientId,
        origin: "https://claude.ai",
        requestedSources: access?.sources ?? remoteSources,
        requestsPhotoPreview: access?.preview ?? false,
        expiresAt: expiresAt, requestsAssistantSend: access?.assistantSend ?? false,
        requestsAssistantReceive: access?.assistantReceive ?? false, oneTime: oneTime
      )
    }

    func validate(_ access: CloudDirectAccess?) throws {
      guard let access else { return }
      try access.validate()
      let messaging = access.assistantSend || access.assistantReceive
      guard messaging ? policy?.supportsAssistantMessaging == true : !remoteSources.isEmpty,
        access.sources.isSubset(of: remoteSources),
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
      let messaging = request.requestsAssistantSend || request.requestsAssistantReceive
      guard messaging ? device.policy?.supportsAssistantMessaging == true : !requested.isEmpty
      else { return nil }
      let sources = request.requestedSources.intersection(requested).filter { !$0.isExpanded }
      return CloudAuthorizedGrant(
        grantId: id, clientId: request.clientId, clientName: "Mock AI Client",
        deviceId: deviceId, sources: sources,
        allowsPhotoPreview: request.requestsPhotoPreview
          && device.policy?.photoPreviewAllowed == true
          && !sources.isDisjoint(with: [.photos, .immich]),
        expiresAt: expires, catalogRevision: messaging ? 2 : 1, requestedSources: requested,
        requestedContentSources: device.remoteContentSources.intersection(requested),
        pendingApproval: directCeiling == nil && requested.contains(where: \.isExpanded),
        allowsAssistantSend: request.requestsAssistantSend,
        allowsAssistantReceive: request.requestsAssistantReceive)
    }
  }
}

extension MockCloudBridgeClient {
  public func issuePairingCode(deviceId: String, directAccess: CloudDirectAccess)
    async throws -> CloudPairingRequest
  {
    try await issuePairingCode(deviceId: deviceId, directAccess: directAccess, oneTime: false)
  }
}
