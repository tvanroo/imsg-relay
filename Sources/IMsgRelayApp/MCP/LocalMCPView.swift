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
          "All local assistants share the same read permissions. Changing sources affects every connected app."
      ) {
        HStack(spacing: 8) {
          Button("Re-scan") {
            Task { await mcpVM.refreshAll(from: vm) }
          }
          .accessibilityLabel("Re-scan permissions and local AI clients")

          Button(mcpVM.isProbingServer ? "Probing…" : "Probe Server") {
            Task { await mcpVM.probeLocalMCPServer() }
          }
          .buttonStyle(.borderedProminent)
          .disabled(mcpVM.isProbingServer)
          .accessibilityLabel("Run stdio MCP server self-test")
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
      LocalMCPSecurityCard(mcpVM: mcpVM)
      LocalMCPSourcesCard(vm: vm, mcpVM: mcpVM)
      if focusedID == nil { LocalMCPHarnessesCard(mcpVM: mcpVM) }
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
      subtitle: "imsg mcp runs under your macOS user account with all 5 sources defaulting to OFF.",
      systemImage: "shield.lefthalf.filled",
      tint: .teal
    ) {
      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 8) {
          RelayPill(text: "Policy v\(mcpVM.policy.policyVersion)", tint: .secondary)
          RelayPill(
            text: "\(mcpVM.policy.local.count)/\(MCPSource.allCases.count) Approved",
            tint: mcpVM.policy.local.isEmpty ? .orange : .green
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

private struct LocalMCPSourcesCard: View {
  @ObservedObject var vm: RelayViewModel
  @ObservedObject var mcpVM: RelayMCPViewModel

  var body: some View {
    RelayCard(
      title: "Local Source Consent",
      subtitle:
        "Each source requires both your explicit MCP Approved toggle and macOS TCC authorization.",
      systemImage: "checklist",
      tint: .blue
    ) {
      VStack(alignment: .leading, spacing: 10) {
        if mcpVM.policy.local.isEmpty {
          HStack(spacing: 8) {
            Image(systemName: "info.circle")
              .foregroundStyle(.orange)
            Text(
              "All 5 sources are currently OFF. Enable one or more sources below to expose them to local MCP clients."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
          }
          .padding(10)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }

        ForEach(MCPSource.allCases, id: \.self) { source in
          LocalSourceRow(source: source, vm: vm, mcpVM: mcpVM)
        }
      }
    }
  }
}

struct LocalSourceRow: View {
  let source: MCPSource
  @ObservedObject var vm: RelayViewModel
  @ObservedObject var mcpVM: RelayMCPViewModel

  private var isApproved: Bool {
    mcpVM.policy.local.contains(source)
  }

  private var tccStatus: TCCAuthorizationStatus {
    mcpVM.tccStatuses[source] ?? .notDetermined
  }

  var body: some View {
    HStack(spacing: 12) {
      RelayIconBadge(systemImage: source.systemImage, tint: source.tintColor, size: 30)

      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 6) {
          Text(source.displayName)
            .font(.subheadline.weight(.medium))
          RelayPill(text: tccStatus.displayName, tint: tccStatus.tintColor)
          if isApproved && tccStatus != .authorized {
            RelayPill(text: "Needs \(source.permissionRequirementLabel)", tint: .orange)
          }
        }
        Text(source.descriptionText)
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      Spacer(minLength: 8)

      if tccStatus != .authorized {
        remediationControls
      }

      Toggle(
        "MCP Approved",
        isOn: Binding(
          get: { isApproved },
          set: { mcpVM.setLocalSource(source, enabled: $0) }
        )
      )
      .labelsHidden()
      .toggleStyle(.switch)
      .accessibilityLabel("Approve \(source.displayName) for Local MCP")
    }
    .padding(10)
    .background(
      Color(nsColor: .windowBackgroundColor).opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
  }

  @ViewBuilder
  private var remediationControls: some View {
    HStack(spacing: 6) {
      switch source {
      case .photos:
        Button("Grant Access") {
          vm.requestPhotosPermission()
        }
        .controlSize(.small)
        .accessibilityLabel("Grant Photos Access")
        Button("System Settings") {
          vm.openPhotosSettings()
        }
        .controlSize(.small)
        .accessibilityLabel("Open Photos Privacy Settings")
      case .contacts:
        Button("Grant Access") {
          vm.requestContactsPermission()
        }
        .controlSize(.small)
        .accessibilityLabel("Grant Contacts Access")
        Button("System Settings") {
          vm.openContactsSettings()
        }
        .controlSize(.small)
        .accessibilityLabel("Open Contacts Privacy Settings")
      case .immich:
        Text("Configure in Destinations")
          .font(.caption2)
          .foregroundStyle(.secondary)
      case .messages, .notes, .voiceMemos:
        Button("System Settings") {
          vm.openFullDiskAccessSettings()
        }
        .controlSize(.small)
        .accessibilityLabel("Open Full Disk Access Settings")
      }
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
        "Inspect diffs before writing user-scope configuration. Every install saves an undo receipt.",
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
  @ObservedObject var mcpVM: RelayMCPViewModel

  private var isBusy: Bool { mcpVM.harnessBusyID == detection.harness }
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
        .disabled(!plan.willModify && plan.conflictReason != nil)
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
