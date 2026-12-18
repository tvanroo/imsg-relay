import Foundation
import RelayMCP
import RelayReadModel

/// Match a copied preset to its signed setup reference. Never retain the polling receipt here.
struct BrowserPairingDraft {
  let reference: String
  let expires: Date
  let device: String
  let endpoint: URL
  let draft: DirectPairingDraft

  func matches(_ review: PairingReview) -> Bool {
    review.request.setupReference == reference && device == review.deviceID
      && endpoint == review.endpoint
  }
}

struct PartialPairing {
  let device: String
  let endpoint: URL
  let client: String
  let grant: String
  let localSaveFailed: Bool
}

extension RelayMCPViewModel {
  func bindPairingDraft(_ draft: DirectPairingDraft, to setup: BrowserSetup) {
    guard let device = cloudState.deviceId, let issued = activePairingRequest, issued.oneTime else {
      return
    }
    nextPairingDraft = BrowserPairingDraft(
      reference: setup.reference, expires: min(setup.expires, issued.expiresAt), device: device,
      endpoint: activeEndpointResolution.apiOrigin, draft: draft)
  }

  func initialPairingSelection(for review: PairingReview, at now: Date = Date()) -> PairingSelection
  {
    let sources = review.request.requestedSources.intersection(policy.supportedRemoteSources)
    guard let seed = nextPairingDraft, seed.matches(review), seed.expires > now,
      activePairingRequest?.oneTime == true
    else {
      return PairingSelection(excluded: sources, available: sources)
    }
    // Preserve explicit exceptions even if every selected source is now unavailable.
    // The picker intersects the snapshot with both current limits and requested scope.
    return PairingSelection.starting(from: seed.draft, policy: policy, sources: sources)
  }

  func recordPartialPairing(_ review: PairingReview, localSaveFailed: Bool) {
    guard let grant = review.request.grantId, cloudState.deviceId == review.deviceID,
      activeEndpointResolution.apiOrigin == review.endpoint, !isTornDown
    else { return }
    if nextPairingDraft?.matches(review) == true { clearPairingRequest() }
    partialPairing = PartialPairing(
      device: review.deviceID, endpoint: review.endpoint, client: review.request.clientId,
      grant: grant, localSaveFailed: localSaveFailed)
  }

  var partialPairingMessage: String? {
    guard let issue = partialPairing, issue.device == cloudState.deviceId,
      issue.endpoint == activeEndpointResolution.apiOrigin
    else { return nil }
    let suffix = issue.grant.suffix(8)
    if let grant = grants.first(where: {
      $0.grantId == issue.grant && $0.clientId == issue.client
        && $0.isActive(on: issue.device, at: Date())
    }) {
      guard issue.localSaveFailed, grant.grantRevision == 1 else { return nil }
      return
        "Connected to \(grant.connectionLabel). Some locations weren’t saved on this Mac. Review Edit access in AI Assistants."
    }
    if issue.localSaveFailed {
      return
        "Cloud Bridge approved …\(suffix), but this Mac couldn’t save all locations. Check AI Assistants after browser setup."
    }
    return
      "Cloud Bridge approved …\(suffix), but setup timed out. Check AI Assistants before starting a new connection."
  }
}
