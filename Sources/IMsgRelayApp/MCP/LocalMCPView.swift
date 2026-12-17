import RelayMCP
import RelayReadModel
import SwiftUI

struct LocalMCPView: View {
  @ObservedObject var vm: RelayViewModel
  @ObservedObject var mcpVM: RelayMCPViewModel
  var focusedID: String? = nil

  var body: some View {
    RelayPageContainer {
      RelayPageHeader(
        title: "Local MCP",
        subtitle:
          "Free, read-only access on this Mac. Choose shared limits first, then review each assistant. Saved copies are separate."
      ) {
        HStack(spacing: 8) {
          Button("Re-scan") {
            Task { await mcpVM.refreshAll(from: vm) }
          }
          .accessibilityLabel("Re-scan permissions and local AI clients")

          if !mcpVM.policy.usesIndividualLocalAccess {
            Button(mcpVM.isProbingServer ? "Probing…" : "Probe legacy server") {
              Task { await mcpVM.probeLocalMCPServer() }
            }
            .buttonStyle(.borderedProminent)
            .disabled(
              mcpVM.isProbingServer || !mcpVM.policy.local.contains(where: { !$0.isExpanded })
            )
            .accessibilityLabel("Run stdio MCP server self-test")
          }
        }
      }

      if let error = mcpVM.mcpErrorMessage {
        MCPErrorBanner(message: error) {
          mcpVM.mcpErrorMessage = nil
        }
      }

      if let focusedID {
        LocalMCPHarnessesCard(mcpVM: mcpVM, focusedID: focusedID)
      }
      LocalMCPSourcesCard(vm: vm, mcpVM: mcpVM)
      if focusedID == nil { LocalMCPHarnessesCard(mcpVM: mcpVM) }
      DisclosureGroup("Tools and security") { LocalMCPSecurityCard(mcpVM: mcpVM) }
    }
    .task {
      await mcpVM.refreshAll(from: vm)
    }
    .sheet(
      isPresented: Binding(
        get: { mcpVM.activePlan != nil },
        set: { if !$0 { mcpVM.activePlan = nil } }
      )
    ) {
      if let plan = mcpVM.activePlan {
        HarnessDiffPreviewSheet(
          plan: plan,
          replaceConflicting: mcpVM.activePlanReplaceConflicting,
          mcpVM: mcpVM
        )
      }
    }
  }
}

private struct LocalMCPSecurityCard: View {
  @ObservedObject var mcpVM: RelayMCPViewModel

  var body: some View {
    RelayCard(
      title: "Read-Only Tool Contract",
      subtitle: "Local assistants run under your macOS user account. Each source starts off.",
      systemImage: "shield.lefthalf.filled",
      tint: .teal
    ) {
      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 8) {
          RelayPill(text: "Policy v\(mcpVM.policy.policyVersion)", tint: .secondary)
          RelayPill(
            text:
              "\(mcpVM.policy.supportedLocalSources.count)/\(LiveScopedReaders.supportedSources.count) Approved",
            tint: mcpVM.policy.supportedLocalSources.isEmpty ? .orange : .green
          )
          if let probe = mcpVM.serverProbeResult {
            RelayPill(
              text: probe.passed
                ? "Probe Passed (\(probe.discoveredTools.count) tools)" : "Probe Failed",
              tint: probe.passed ? .green : .red,
              systemImage: probe.passed ? "checkmark.circle.fill" : "xmark.octagon.fill"
            )
          }
        }

        ForEach(MCPToolCatalog.allTools, id: \.name) { tool in
          HStack(alignment: .top, spacing: 8) {
            Text(tool.name.rawValue)
              .font(.caption.monospaced().weight(.semibold))
              .frame(width: 112, alignment: .leading)
            Text(tool.description)
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }

        Text(
          "Security note: Local MCP clients execute `imsg mcp` as your macOS user, "
            + "so keep only trusted apps installed and approve only the sources you want exposed."
        )
        .font(.caption2)
        .foregroundStyle(.secondary)
      }
    }
  }
}

struct LocalMCPSourcesCard: View {
  @ObservedObject var vm: RelayViewModel
  @ObservedObject var mcpVM: RelayMCPViewModel

  var body: some View {
    RelayCard(
      title: "Access on this Mac",
      subtitle: mcpVM.policy.usesIndividualLocalAccess
        ? "Each local assistant needs its own approval. New connections start with no access."
        : "Messages, Photos, Notes, Voice Memos, Contacts and Immich are shared when enabled. "
          + "Choose Review access on a local assistant to set individual permissions.",
      systemImage: "checklist", tint: .blue
    ) {
      Text(
        """
        Search only lets assistants find items by their visible details. Full content also lets them read \
        eligible text. Neither allows changes. Turning a source off here disables cloud access too.
        """
      )
      .font(.callout).foregroundStyle(.secondary)
      SourceAccessGroups(vm: vm, mcpVM: mcpVM)
    }
  }
}

private struct LocalMCPHarnessesCard: View {
  @ObservedObject var mcpVM: RelayMCPViewModel
  var focusedID: String? = nil

  var body: some View {
    RelayCard(
      title: "Local AI clients",
      subtitle:
        "Review what each assistant can read. Mac Relay saves your previous setup when you install.",
      systemImage: "server.rack",
      tint: .indigo
    ) {
      if mcpVM.harnessDetections.isEmpty {
        HStack {
          ProgressView()
            .controlSize(.small)
          Text("Scanning installed AI clients…")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      } else {
        VStack(alignment: .leading, spacing: 10) {
          ForEach(
            mcpVM.harnessDetections.filter { focusedID == nil || $0.harness.rawValue == focusedID },
            id: \.harness
          ) { detection in
            HarnessDetectionRow(detection: detection, mcpVM: mcpVM)
          }
        }
      }
    }
  }
}

private struct HarnessDetectionRow: View {
  let detection: HarnessDetectionResult
  @State private var editing: AssistantTarget?
  @ObservedObject var mcpVM: RelayMCPViewModel

  private var isBusy: Bool { mcpVM.harnessBusyID != nil }
  private var hasReceipt: Bool { mcpVM.receiptsByHarness[detection.harness] != nil }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(alignment: .top, spacing: 10) {
        VStack(alignment: .leading, spacing: 4) {
          HStack(spacing: 6) {
            RelayPill(text: "Adapter \(detection.harness.adapterCode)", tint: .secondary)
            Text(detection.harness.displayName)
              .font(.subheadline.weight(.semibold))
            statusPill
          }
          Text(detection.targetPath.path)
            .font(.caption2.monospaced())
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
        }

        Spacer(minLength: 8)
        actionButtons
      }

      if detection.status == .configured {
        Text(readSummary).font(.callout).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
        localAccess
      }
      if mcpVM.policy.localAssistants[detection.harness.rawValue] != nil,
        mcpVM.localIdentity(for: detection.harness) == nil
      {
        Text(
          "The saved connection no longer matches this configuration. Its previous launcher may still have access."
        )
        .font(.callout).foregroundStyle(.orange)
        Button("Revoke previous connection", role: .destructive) {
          mcpVM.revokeLocalAccess(detection.harness)
        }
        .disabled(mcpVM.harnessBusyID != nil)
      }
      if case .conflict(let reason) = detection.status {
        Text("Conflict: \(reason)")
          .font(.caption)
          .foregroundStyle(.orange)
      } else if case .unsupportedRemote(let reason) = detection.status {
        Text("Remote gateway unsupported: \(reason)")
          .font(.caption)
          .foregroundStyle(.red)
      } else if case .error(let reason) = detection.status {
        Text("Error: \(reason)")
          .font(.caption)
          .foregroundStyle(.red)
      }

      if let note = mcpVM.harnessMessages[detection.harness] {
        Text(note)
          .font(.caption)
          .foregroundStyle(.secondary)
      } else if detection.status == .configured {
        Text(detection.harness.restartHint)
          .font(.caption2)
          .foregroundStyle(.tertiary)
      }
    }
    .padding(12)
    .background(
      Color(nsColor: .windowBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
  }

  private var readSummary: String {
    let identified = mcpVM.localIdentity(for: detection.harness) != nil
    if mcpVM.policy.usesIndividualLocalAccess && !identified {
      return "Access is off. Choose Review access to reconnect this assistant."
    }
    let sources = mcpVM.effectiveLocalSources(for: detection.harness)
    guard !sources.isEmpty else { return "No read access. Choose Review access to allow sources." }
    let shared = !mcpVM.policy.usesIndividualLocalAccess
    let names = MCPSource.allCases.filter(sources.contains).map {
      shared && !$0.isExpanded ? $0.displayName + " (shared)" : $0.displayName
    }
    return "Read only · " + names.joined(separator: ", ")
  }

  private var localAccess: some View {
    HStack {
      Button("Review access…") {
        if let identity = mcpVM.beginLocalAccess(for: detection.harness) {
          editing = .local(detection.harness, identity)
        }
      }
      if mcpVM.localIdentity(for: detection.harness) != nil {
        Button("Check access") { Task { await mcpVM.probeAssistant(detection.harness) } }
        if !mcpVM.policy.usesIndividualLocalAccess {
          Menu("More") {
            Button("Use shared sources only…") {
              Task { await mcpVM.previewInstall(for: detection.harness) }
            }
          }.fixedSize()
        }
      }
    }
    .controlSize(.small).disabled(mcpVM.harnessBusyID != nil)
    .sheet(
      item: $editing, onDismiss: { mcpVM.localAccessDraft = nil },
      content: { target in
        AssistantEditor(mcpVM: mcpVM, target: target)
      })
  }

  private var statusPill: some View {
    let (label, color): (String, Color) =
      switch detection.status {
      case .configured: ("Configured", .green)
      case .availableNotConfigured: ("Available", .blue)
      case .notInstalled: ("Not Installed", .gray)
      case .conflict: ("Conflict", .orange)
      case .unsupportedRemote: ("Unsupported Remote", .red)
      case .error: ("Error", .red)
      }
    return RelayPill(text: label, tint: color)
  }

  @ViewBuilder
  private var actionButtons: some View {
    HStack(spacing: 6) {
      switch detection.status {
      case .configured:
        Button("Remove") {
          Task { await mcpVM.removeHarness(detection.harness) }
        }
        .controlSize(.small)
        .disabled(isBusy)
        .accessibilityLabel("Remove Mac Relay from \(detection.harness.displayName)")
      case .conflict:
        Button("Preview Diff") {
          Task { await mcpVM.previewInstall(for: detection.harness, replaceConflicting: true) }
        }
        .controlSize(.small)
        .disabled(isBusy)
        Button("Repair") {
          Task { await mcpVM.installHarness(detection.harness, replaceConflicting: true) }
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
        .disabled(isBusy)
        .accessibilityLabel("Repair Mac Relay in \(detection.harness.displayName)")
      case .availableNotConfigured, .notInstalled:
        Button("Preview Diff") {
          Task { await mcpVM.previewInstall(for: detection.harness, replaceConflicting: false) }
        }
        .controlSize(.small)
        .disabled(isBusy)
        Button("Install") {
          Task { await mcpVM.installHarness(detection.harness, replaceConflicting: false) }
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
        .disabled(isBusy)
        .accessibilityLabel("Install Mac Relay in \(detection.harness.displayName)")
      case .unsupportedRemote, .error:
        if hasReceipt {
          Button("Remove") {
            Task { await mcpVM.removeHarness(detection.harness) }
          }
          .controlSize(.small)
          .disabled(isBusy)
        }
      }

      if detection.harness.supportsAutoCLI {
        Button("Probe") {
          Task { await mcpVM.probeClient(detection.harness) }
        }
        .controlSize(.small)
        .disabled(isBusy)
        .accessibilityLabel("Probe \(detection.harness.displayName) CLI registration")
      }
    }
  }
}

private struct HarnessDiffPreviewSheet: View {
  let plan: HarnessInstallPlan
  let replaceConflicting: Bool
  @ObservedObject var mcpVM: RelayMCPViewModel

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        VStack(alignment: .leading, spacing: 4) {
          Text("Preview Config Diff — \(plan.harness.displayName)")
            .font(.headline)
          Text(plan.targetPath.path)
            .font(.caption.monospaced())
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
        }
        Spacer()
      }

      if mcpVM.previewAssistantToken != nil {
        Text(
          """
          Adds a private launcher credential to this client’s configuration and restricts the file to your Mac \
          user. Choose Review access after installation to allow sources. Your assistant can retain \
          approved results.
          """
        )
      } else if mcpVM.policy.localAssistants[plan.harness.rawValue] != nil {
        Text(
          "Switching to the legacy catalog removes expanded permissions for this assistant. Shared sources remain available."
        ).foregroundStyle(.orange)
      }
      if let conflict = plan.conflictReason {
        Text("Conflict: \(conflict)")
          .font(.caption)
          .foregroundStyle(.orange)
      }

      ScrollView {
        Text(plan.redactedDiff.isEmpty ? "No changes required." : plan.redactedDiff)
          .font(.caption.monospaced())
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(10)
          .textSelection(.enabled)
      }
      .frame(minHeight: 220, maxHeight: 320)
      .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))

      if let error = mcpVM.mcpErrorMessage { Text(error).foregroundStyle(.orange) }
      Text(plan.harness.restartHint)
        .font(.caption)
        .foregroundStyle(.secondary)

      HStack {
        Button("Cancel") {
          mcpVM.activePlan = nil
        }
        Spacer()
        Button(replaceConflicting ? "Apply Repair" : "Install") {
          Task {
            await mcpVM.installHarness(plan.harness, replaceConflicting: replaceConflicting)
          }
        }
        .buttonStyle(.borderedProminent)
        .disabled(!plan.willModify || mcpVM.harnessBusyID != nil)
      }
    }
    .padding(20)
    .frame(width: 580)
  }
}

private struct MCPErrorBanner: View {
  let message: String
  let onDismiss: () -> Void

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: "exclamationmark.triangle.fill")
        .foregroundStyle(.yellow)
      Text(message)
        .font(.caption)
      Spacer()
      Button("Dismiss", action: onDismiss)
        .buttonStyle(.borderless)
        .font(.caption)
    }
    .padding(10)
    .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
  }
}
