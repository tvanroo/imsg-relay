import Foundation
import RelayMCP
import RelayReadModel

struct LocalAccessDraft {
  let harness: HarnessID
  let token = UUID().uuidString.lowercased()
  let previous: HarnessDetectionResult
  let preimage: Data
  var identity: MCPAssistantIdentity { .local(token: token) }
}

extension AssistantDraft {
  // Registration, local limits and both generations of permissions must commit together.
  func applyLocal(
    to policy: inout MCPPolicySnapshot, harness: HarnessID, identity: MCPAssistantIdentity,
    registering: Bool
  ) throws {
    guard registering || policy.localAssistants[harness.rawValue] == identity
    else { throw MCPErrorPayload.consentChanged() }
    if !policy.usesIndividualLocalAccess,
      individualLocalAccess || legacy != policy.localReadSources(for: identity)
    {
      // Freeze prior grants before registering the new launcher. It starts with no reads.
      try policy.enableIndividualLocalAccess()
    }
    if registering { policy.localAssistants[harness.rawValue] = identity }
    try prepare(&policy, remote: false)
    if policy.usesIndividualLocalAccess {
      // Only an explicit local choice can raise a limit. Bulk reads stay within existing limits.
      guard legacy.subtracting(policy.local).isSubset(of: LiveScopedReaders.supportedSources)
      else { throw MCPErrorPayload.sourceDenied() }
      policy.local.formUnion(legacy)
      try policy.setLocalReadSources(legacy, for: identity, previews: localPreviews)
    }
    try policy.setLocalSelections(selections, for: identity)
  }
}

extension RelayMCPViewModel {
  func beginLocalAccess(for harness: HarnessID) -> MCPAssistantIdentity? {
    localAccessDraft = nil
    if let identity = localIdentity(for: harness) { return identity }
    guard let previous = harnessDetections.first(where: { $0.harness == harness }),
      previous.status == .configured,
      let preimage = try? harnessService.currentPreimageSHA256(for: harness)
    else {
      mcpErrorMessage = "Can’t read this connection. Refresh the assistant list and try again."
      return nil
    }
    let pending = LocalAccessDraft(harness: harness, previous: previous, preimage: preimage)
    localAccessDraft = pending
    return pending.identity
  }

  func canEditLocalAccess(harness: HarnessID, identity: MCPAssistantIdentity) -> Bool {
    if localIdentity(for: harness) == identity { return true }
    guard let pending = localAccessDraft, pending.identity == identity, pending.harness == harness
    else { return false }
    return harnessDetections.contains(pending.previous)
  }

  func saveLocalAccess(
    _ draft: AssistantDraft, harness: HarnessID, identity: MCPAssistantIdentity,
    original: MCPPolicySnapshot
  ) async -> Bool {
    guard harnessBusyID == nil, canEditLocalAccess(harness: harness, identity: identity),
      policyStore.reload() == original, draft.isValid
    else {
      mcpErrorMessage = "This connection changed. Reopen it to see the latest permissions."
      return false
    }
    harnessBusyID = harness
    defer { harnessBusyID = nil }
    if localIdentity(for: harness) == identity {
      let detected = await harnessService.detectStatus(for: harness)
      guard detected.status == .configured, detected.assistantIdentity == identity,
        localIdentity(for: harness) == identity
      else {
        await refreshHarnesses()
        mcpErrorMessage = "The connection changed. Reopen this assistant and review its access."
        return false
      }
      guard saveLocal(draft, harness: harness, identity: identity, original: original)
      else { return false }
      harnessMessages[harness] = "Access saved. \(harness.restartHint)"
      return true
    }
    guard let pending = localAccessDraft, pending.identity == identity else { return false }
    guard
      draft.individualLocalAccess || original.usesIndividualLocalAccess
        || draft.legacy != original.localReadSources(for: identity) || !draft.selections.isEmpty
    else { return true }
    do {
      guard await harnessService.detectStatus(for: harness) == pending.previous,
        try harnessService.currentPreimageSHA256(for: harness) == pending.preimage,
        policyStore.reload() == original, localAccessDraft?.identity == identity
      else {
        throw MCPErrorPayload.consentChanged()
      }
      let outcome = try await harnessService.install(
        for: harness, replaceConflicting: false, expectedPreimageSHA256: pending.preimage,
        preferCLI: false, assistantToken: pending.token)
      guard let receipt = outcome.receipt, receipt.assistantIdentity == identity else {
        throw MCPErrorPayload.consentChanged()
      }
      try receiptStore.save(receipt.preservingOriginalEntry(from: receiptsByHarness[harness]))
      await refreshHarnesses()
      guard
        harnessDetections.contains(where: {
          $0.harness == harness && $0.status == .configured && $0.assistantIdentity == identity
        }), localAccessDraft?.identity == identity
      else { throw MCPErrorPayload.consentChanged() }
      guard
        saveLocal(
          draft, harness: harness, identity: identity, original: original, registering: true)
      else { return false }
      localAccessDraft = nil
      harnessMessages[harness] = "Access saved. \(harness.restartHint)"
      return true
    } catch {
      await refreshHarnesses()
      mcpErrorMessage =
        "Couldn’t update this connection. Reopen it and try again. No new access was granted."
      return false
    }
  }

  private func saveLocal(
    _ draft: AssistantDraft, harness: HarnessID, identity: MCPAssistantIdentity,
    original: MCPPolicySnapshot, registering: Bool = false
  ) -> Bool {
    do {
      policy = try policyStore.update {
        guard $0 == original else { throw MCPErrorPayload.consentChanged() }
        try draft.applyLocal(
          to: &$0, harness: harness, identity: identity, registering: registering)
      }
      if policy.policyVersion != original.policyVersion {
        Task {
          await pushPolicyVersionToTunnel(policy.policyVersion)
          await syncRemotePolicyIfBound()
        }
      }
      mcpErrorMessage = nil
      return true
    } catch {
      policy = policyStore.reload()
      mcpErrorMessage = "Couldn’t save permissions. Reopen this assistant to review its access."
      return false
    }
  }
}
