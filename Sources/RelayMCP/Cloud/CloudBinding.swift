import Foundation

extension CloudStateSnapshot {
  /// A late status reply cannot replace a newer license, resume a trial or undo a disconnect.
  func matchesBinding(_ previous: Self) -> Bool {
    deviceId == previous.deviceId && selectedSlot == previous.selectedSlot
      && trialExpiresAtEpoch == previous.trialExpiresAtEpoch
      && trialEndPending == previous.trialEndPending
      && cachedEntitlementJWT == previous.cachedEntitlementJWT
      && serverEpoch == previous.serverEpoch
  }

  mutating func applyBinding(
    _ entitlement: VerifiedEntitlement, jwt: String, previous: Self?, slot: Int?,
    masked: String?, trialEnd: Date?
  ) throws {
    if let previous {
      guard matchesBinding(previous), !trialEndPending else { throw CancellationError() }
    }
    deviceId = entitlement.deviceId
    plan = entitlement.plan
    entitlementState = entitlement.state
    cachedEntitlementJWT = jwt
    serverEpoch = entitlement.epoch
    // Activation commits the proof and trial lifetime together. Refreshes keep the original end.
    if let slot {
      selectedSlot = slot
      trialEndPending = false
      trialExpiresAtEpoch = trialEnd.map { Int64($0.timeIntervalSince1970) }
      periodEndEpoch = trialExpiresAtEpoch
    }
    if let masked { maskedCode = masked }
  }
}
