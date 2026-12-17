import AppKit
import RelayMCP
import RelayReadModel

struct PendingLocalSetup {
  let identity: MCPAssistantIdentity
  let expires: Date
  let registering: Bool
}

@MainActor
struct LocalSetupClipboard {
  let changeCount: () -> Int
  let copy: (String, Int, Date) -> Bool

  static let system = Self(
    changeCount: { NSPasteboard.general.changeCount },
    copy: { PairingClipboard.copy($0, into: .general, expected: $1, expires: $2) })
}

extension RelayMCPViewModel {
  func startLocalSetup(_ harness: HarnessID) async {
    guard harnessBusyID == nil, requireLocalSetup() else { return }
    guard policy.usesIndividualLocalAccess, policyStore.reload() == policy,
      let detection = harnessDetections.first(where: { $0.harness == harness }),
      detection.status == .availableNotConfigured || detection.status == .configured
    else {
      mcpErrorMessage = "Re-scan your clients and choose individual access before pairing."
      return
    }
    if let identity = localIdentity(for: harness) {
      copyLocalSetup(
        harness, identity: identity, registering: false, expected: localClipboard.changeCount())
    } else if policy.localAssistants[harness.rawValue] != nil {
      mcpErrorMessage =
        "The saved connection changed. Check the previous connection before continuing."
    } else if let pending = pendingLocalSetup[harness], pending.registering,
      pending.identity == detection.assistantIdentity
    {
      copyLocalSetup(
        harness, identity: pending.identity, registering: true,
        expected: localClipboard.changeCount())
    } else {
      await previewInstall(for: harness, expanded: true, forPairing: true)
    }
  }

  func requireLocalSetup() -> Bool {
    guard !isTornDown, localMCPSocketServer?.isRunning == true else {
      mcpErrorMessage = "Reopen Mac Relay to start the local connection, then try again."
      return false
    }
    return true
  }

  func cancelLocalSetup(_ harness: HarnessID) {
    localPairing.cancel(harness)
    pendingLocalSetup[harness] = nil
  }

  func copyLocalSetup(
    _ harness: HarnessID, identity: MCPAssistantIdentity, registering: Bool, expected: Int
  ) {
    cancelLocalSetup(harness)
    guard requireLocalSetup(),
      validLocalSetup(harness, identity: identity, registering: registering),
      let ticket = localPairing.issue(
        for: harness, identity: identity,
        confirm: { [weak self] in
          self?.finishLocalSetup(harness, identity: identity, registering: registering) == true
        })
    else {
      mcpErrorMessage =
        "Check the saved connection and its private file permissions. Re-scan and try again."
      return
    }
    let prompt = """
      Connect this \(harness.displayName) session to my free local Mac Relay server using its saved mac-relay stdio configuration.
      Call local_pair on that local server once with code \(ticket.code) before \(ticket.expires.ISO8601Format()).
      Never repeat, save or forward this code. Leave configuration, permissions and credentials unchanged.
      \(AssistantSetupPrompt.discovery)
      Call sources_list to confirm access. Don’t open personal items or exchange messages during setup.
      If no sources are available, tell me to choose AI Assistants → Local access → \(harness.displayName) → Review access.
      If local_pair is missing, ask me to keep Mac Relay open and reload this client's MCP tools.
      \(cloudPromptAvailability.assistantGuidance) Don’t start a test drive or make a purchase.
      Reply with only the confirmed connection and sources or one useful next step.
      """
    guard localClipboard.copy(prompt, expected, ticket.expires) else {
      cancelLocalSetup(harness)
      mcpErrorMessage = "Couldn’t copy the prompt. Choose Copy AI Prompt again."
      return
    }
    pendingLocalSetup[harness] = PendingLocalSetup(
      identity: identity, expires: ticket.expires, registering: registering)
    assistantChecks[harness] = nil
    harnessMessages[harness] = nil
    mcpErrorMessage = nil
  }

  private func validLocalSetup(
    _ harness: HarnessID, identity: MCPAssistantIdentity, registering: Bool
  ) -> Bool {
    guard !isTornDown, localMCPSocketServer?.isRunning == true,
      policy.usesIndividualLocalAccess, policyStore.reload() == policy,
      !policyStore.lastLoadWasCorrupt,
      policy.localAssistants[harness.rawValue] == (registering ? nil : identity),
      !registering || receiptsByHarness[harness]?.assistantIdentity == identity
    else { return false }
    do {
      try harnessService.verifyLocalLauncher(for: harness, identity: identity)
      return true
    } catch {
      return false
    }
  }

  private func finishLocalSetup(
    _ harness: HarnessID, identity: MCPAssistantIdentity, registering: Bool
  ) -> Bool {
    defer { pendingLocalSetup[harness] = nil }
    do {
      guard pendingLocalSetup[harness]?.identity == identity, harnessBusyID != harness,
        validLocalSetup(harness, identity: identity, registering: registering), !Task.isCancelled
      else { throw MCPErrorPayload.consentChanged() }
      if registering {
        policy = try policyStore.update {
          guard $0 == policy, $0.usesIndividualLocalAccess,
            $0.localAssistants[harness.rawValue] == nil,
            !$0.localAssistants.values.contains(identity),
            $0.localReadSources(for: identity).isEmpty, $0.selections(for: identity).isEmpty
          else { throw MCPErrorPayload.consentChanged() }
          $0.localAssistants[harness.rawValue] = identity
        }
      }
      harnessMessages[harness] =
        registering
        ? "Connected. Choose Review access to allow sources."
        : "Connected. Your access settings are unchanged."
      return true
    } catch {
      harnessMessages[harness] = "Setup changed. Re-scan this client and copy a new prompt."
      return false
    }
  }
}
