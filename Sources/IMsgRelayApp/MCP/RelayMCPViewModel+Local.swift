import CryptoKit
import Foundation
import RelayCore
import RelayMCP
import RelayReadModel

extension MCPPolicyStore {
  static func appStore(at url: URL = RelayCorePaths.mcpPolicyFile) -> MCPPolicyStore {
    MCPPolicyStore(fileURL: url, individualAccessByDefault: true)
  }
}

// MARK: - Local Harness Management

extension RelayMCPViewModel {
  func refreshHarnesses() async {
    isRefreshingHarnesses = true
    defer { isRefreshingHarnesses = false }

    harnessDetections = await harnessService.detectAll()
    do {
      receiptsByHarness = try receiptStore.loadAll()
    } catch {
      mcpErrorMessage = "Failed to load harness receipts: \(error.localizedDescription)"
    }
  }

  func previewInstall(
    for harness: HarnessID, replaceConflicting: Bool = false, expanded: Bool = false,
    forPairing: Bool = false
  ) async {
    harnessBusyID = harness
    defer { harnessBusyID = nil }
    do {
      let identified = expanded || policy.usesIndividualLocalAccess
      let token = identified ? UUID().uuidString.lowercased() : nil
      let preimage = try harnessService.currentPreimageSHA256(for: harness)
      let plan = try await harnessService.previewInstall(
        for: harness,
        replaceConflicting: replaceConflicting, assistantToken: token
      )
      previewForPairing = forPairing
      previewPreimage = preimage
      previewAssistantToken = token
      activePlanReplaceConflicting = replaceConflicting
      activePlan = plan
      mcpErrorMessage = nil
    } catch {
      mcpErrorMessage = error.localizedDescription
    }
  }

  func installHarness(_ harness: HarnessID, replaceConflicting: Bool = false) async {
    harnessBusyID = harness
    defer { harnessBusyID = nil }
    do {
      let previewed = activePlan?.harness == harness
      let pairing = previewed && previewForPairing
      let expectedClipboard = pairing ? localClipboard.changeCount() : 0
      let original = policy
      if pairing {
        guard requireLocalSetup(), original.usesIndividualLocalAccess, !replaceConflicting,
          original.localAssistants[harness.rawValue] == nil
        else {
          activePlan = nil
          mcpErrorMessage = "The connection changed. Re-scan and copy a fresh prompt."
          return
        }
      }
      let needsIdentity = original.usesIndividualLocalAccess
      let token =
        previewed ? previewAssistantToken : (needsIdentity ? UUID().uuidString.lowercased() : nil)
      guard policyStore.reload() == original, !needsIdentity || token != nil else {
        activePlan = nil
        policy = policyStore.snapshot()
        mcpErrorMessage = "Access changed. Review the connection again before installing."
        return
      }
      if previewed, try harnessService.currentPreimageSHA256(for: harness) != previewPreimage {
        activePlan = nil
        mcpErrorMessage = "The client configuration changed. Review a fresh preview."
        return
      }
      cancelLocalSetup(harness)
      // Revoke before modifying the launcher. A stale client process may still hold its previous token.
      if policy.localAssistants[harness.rawValue] != nil {
        policy = try policyStore.update {
          guard $0 == original else { throw MCPErrorPayload.consentChanged() }
          $0.localAssistants[harness.rawValue] = nil
        }
      }
      let beforeInstall = policy
      let outcome = try await harnessService.install(
        for: harness,
        replaceConflicting: replaceConflicting,
        expectedPreimageSHA256: previewed ? previewPreimage : nil,
        preferCLI: false, assistantToken: token
      )
      if let receipt = outcome.receipt {
        try receiptStore.save(receipt.preservingOriginalEntry(from: receiptsByHarness[harness]))
      }
      if let token {
        let identity = MCPAssistantIdentity.local(token: token)
        guard outcome.receipt?.assistantIdentity == identity else {
          throw MCPErrorPayload.consentChanged()
        }
        if pairing {
          activePlan = nil
          await refreshHarnesses()
          copyLocalSetup(
            harness, identity: identity, registering: true, expected: expectedClipboard)
          return
        }
        policy = try policyStore.update {
          guard $0 == beforeInstall else { throw MCPErrorPayload.consentChanged() }
          $0.localAssistants[harness.rawValue] = identity
        }
      }
      activePlan = nil
      if needsIdentity {
        harnessMessages[harness] =
          "Installed. Choose Review access to allow sources. \(harness.restartHint)"
      } else {
        harnessMessages[harness] =
          outcome.plan.willModify
          ? "Installed. \(harness.restartHint)" : "Already configured."
      }
      mcpErrorMessage = nil
      await refreshHarnesses()
    } catch {
      mcpErrorMessage = error.localizedDescription
    }
  }

  func revokeLocalAccess(_ harness: HarnessID) {
    cancelLocalSetup(harness)
    do {
      policy = try policyStore.update { $0.localAssistants[harness.rawValue] = nil }
      harnessMessages[harness] =
        policy.usesIndividualLocalAccess
        ? "Access revoked. Choose Review access to reconnect."
        : "Individual permissions removed. Shared sources are still available."
      mcpErrorMessage = nil
    } catch {
      mcpErrorMessage =
        "Couldn’t remove this permission. Prior access still applies. Check available space and retry."
    }
  }

  func removeHarness(_ harness: HarnessID) async {
    cancelLocalSetup(harness)
    harnessBusyID = harness
    defer { harnessBusyID = nil }
    do {
      let resolvedPath = try harnessService.environment.resolveTargetPath(for: harness)
      let targetPath =
        receiptsByHarness[harness]?.targetPath
        ?? harnessDetections.first(where: { $0.harness == harness })?.targetPath
        ?? resolvedPath
      let receipt =
        receiptsByHarness[harness]
        ?? HarnessInstallReceipt(
          harness: harness,
          targetPath: targetPath,
          previousEntryJSONOrTOML: nil,
          assistantIdentity: harnessDetections.first(where: { $0.harness == harness })?
            .assistantIdentity
        )
      policy = try policyStore.update { $0.localAssistants[harness.rawValue] = nil }
      let outcome = try await harnessService.undo(receipt: receipt, preferCLI: false)
      try receiptStore.remove(for: harness)
      harnessMessages[harness] =
        outcome.restoredPreviousEntry
        ? "Removed Mac Relay and restored previous entry."
        : "Removed Mac Relay from configuration."
      mcpErrorMessage = nil
      await refreshHarnesses()
    } catch {
      mcpErrorMessage = error.localizedDescription
    }
  }

  func probeClient(_ harness: HarnessID) async {
    harnessBusyID = harness
    defer { harnessBusyID = nil }
    assistantChecks[harness] = nil
    let result = await harnessService.probeClientRegistration(for: harness)
    switch result {
    case .notApplicable:
      harnessMessages[harness] = "CLI probe not applicable for \(harness.displayName)."
    case .cliUnavailable:
      if harnessDetections.first(where: { $0.harness == harness })?.status == .configured {
        harnessMessages[harness] =
          "Configured via config file (optional CLI binary not on PATH)."
      } else {
        harnessMessages[harness] = "CLI binary not found on PATH (config file install still works)."
      }
    case .passed(let summary):
      let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
      harnessMessages[harness] =
        trimmed.isEmpty
        ? "CLI probe passed."
        : "CLI probe passed: \(String(trimmed.prefix(120)))"
    case .failed(let reason):
      harnessMessages[harness] = "CLI probe failed: \(reason)"
    }
  }

  func connectionNote(for harness: HarnessID) -> String? {
    assistantChecks[harness] ?? harnessMessages[harness]
  }

  func probeAssistant(_ harness: HarnessID) async {
    guard let identity = localIdentity(for: harness) else { return }
    let original = policy
    assistantChecks[harness] = nil
    harnessBusyID = harness
    defer { harnessBusyID = nil }
    do {
      let sources = try await harnessService.probeAssistant(
        for: harness, expectedIdentity: identity)
      finishAssistantCheck(sources, for: harness, identity: identity, original: original)
    } catch {
      finishAssistantCheck(nil, for: harness, identity: identity, original: original)
    }
  }

  func finishAssistantCheck(
    _ sources: Set<MCPSource>?, for harness: HarnessID,
    identity: MCPAssistantIdentity, original: MCPPolicySnapshot
  ) {
    policy = policyStore.reload()
    guard policy == original, localIdentity(for: harness) == identity else { return }
    guard let sources, sources.isSubset(of: effectiveLocalSources(for: harness)) else {
      assistantChecks[harness] = "Couldn’t confirm access. Review this connection and try again."
      return
    }
    let names = sources.map(\.displayName).sorted().joined(separator: ", ")
    assistantChecks[harness] =
      names.isEmpty
      ? "Connected. No sources are available. Check the assistant’s permissions."
      : "Available to this assistant · " + names
  }

  func probeLocalMCPServer() async {
    let original = policy
    isProbingServer = true
    defer { isProbingServer = false }
    do {
      let source = policy.local.first(where: { !$0.isExpanded }) ?? .messages
      let result = try await harnessService.probeServer(
        profile: .serverDiscover,
        source: source.rawValue,
        limit: 5
      )
      policy = policyStore.reload()
      guard policy == original, !policy.usesIndividualLocalAccess else { return }
      serverProbeResult = result
      mcpErrorMessage = nil
    } catch {
      serverProbeResult = nil
      mcpErrorMessage = "Local MCP server probe failed: \(error.localizedDescription)"
    }
  }
}
