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
    if localIdentity(for: harness) == identity {
      return saveLocal(draft, harness: harness, identity: identity, original: original)
    }
    guard let pending = localAccessDraft, pending.identity == identity,
      canEditLocalAccess(harness: harness, identity: identity),
      harnessBusyID == nil, policyStore.snapshot() == original, draft.isValid
    else {
      mcpErrorMessage = "This connection changed. Reopen it to see the latest permissions."
      return false
    }
    guard !draft.selections.isEmpty else { return true }
    harnessBusyID = harness
    defer { harnessBusyID = nil }
    do {
      guard await harnessService.detectStatus(for: harness) == pending.previous,
        try harnessService.currentPreimageSHA256(for: harness) == pending.preimage,
        policyStore.snapshot() == original, localAccessDraft?.identity == identity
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
      policy = try policyStore.update {
        guard $0 == original else { throw MCPErrorPayload.consentChanged() }
        $0.localAssistants[harness.rawValue] = identity
      }
      localAccessDraft = nil
      guard saveLocal(draft, harness: harness, identity: identity, original: policy) else {
        return false
      }
      harnessMessages[harness] = "Access saved. \(harness.restartHint)"
      return true
    } catch {
      await refreshHarnesses()
      mcpErrorMessage =
        "Couldn’t update this connection. Reopen it and try again. No new access was granted."
      return false
    }
  }
}
