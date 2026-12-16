import CryptoKit
import Foundation
import RelayCore
import RelayMCP
import RelayReadModel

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
    for harness: HarnessID, replaceConflicting: Bool = false, expanded: Bool = false
  ) async {
    harnessBusyID = harness
    defer { harnessBusyID = nil }
    do {
      let token = expanded ? UUID().uuidString.lowercased() : nil
      let preimage = try harnessService.currentPreimageSHA256(for: harness)
      let plan = try await harnessService.previewInstall(
        for: harness,
        replaceConflicting: replaceConflicting, assistantToken: token
      )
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
      let token = previewed ? previewAssistantToken : nil
      if previewed, try harnessService.currentPreimageSHA256(for: harness) != previewPreimage {
        activePlan = nil
        mcpErrorMessage = "The client configuration changed. Review a fresh preview."
        return
      }
      // Revoke before modifying the launcher. A stale client process may still hold its previous token.
      if policy.localAssistants[harness.rawValue] != nil {
        policy = try policyStore.update { $0.localAssistants[harness.rawValue] = nil }
      }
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
        policy = try policyStore.update {
          $0.localAssistants[harness.rawValue] = .local(token: token)
        }
      }
      activePlan = nil
      harnessMessages[harness] =
        outcome.plan.willModify
        ? "Installed. \(harness.restartHint)"
        : "Already configured."
      mcpErrorMessage = nil
      await refreshHarnesses()
    } catch {
      mcpErrorMessage = error.localizedDescription
    }
  }

  func revokeLocalAccess(_ harness: HarnessID) {
    do {
      policy = try policyStore.update { $0.localAssistants[harness.rawValue] = nil }
      harnessMessages[harness] = "Expanded access revoked. Shared local permissions still apply."
      mcpErrorMessage = nil
    } catch {
      mcpErrorMessage =
        "Couldn’t remove this permission. Prior access still applies. Check available space and retry."
    }
  }

  func removeHarness(_ harness: HarnessID) async {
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

  func probeAssistant(_ harness: HarnessID) async {
    guard let identity = localIdentity(for: harness) else { return }
    harnessBusyID = harness
    defer { harnessBusyID = nil }
    do {
      let sources = try await harnessService.probeAssistant(
        for: harness, expectedIdentity: identity)
      guard localIdentity(for: harness) == identity else { return }
      let names = sources.map(\.displayName).sorted().joined(separator: ", ")
      harnessMessages[harness] =
        names.isEmpty
        ? "Connected. No sources are available. Check the assistant’s permissions."
        : "Available to this assistant · " + names
    } catch {
      harnessMessages[harness] = "Couldn’t check this client. Re-scan and verify its configuration."
    }
  }

  func probeLocalMCPServer() async {
    isProbingServer = true
    defer { isProbingServer = false }
    do {
      let source = policy.local.first(where: { !$0.isExpanded }) ?? .messages
      let result = try await harnessService.probeServer(
        profile: .serverDiscover,
        source: source.rawValue,
        limit: 5
      )
      serverProbeResult = result
      mcpErrorMessage = nil
    } catch {
      serverProbeResult = nil
      mcpErrorMessage = "Local MCP server probe failed: \(error.localizedDescription)"
    }
  }
}
