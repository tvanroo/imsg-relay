import AppKit
import RelayMCP
import RelayReadModel
import SwiftUI

struct CloudPairingAndGrantsCard: View {
  @ObservedObject var mcpVM: RelayMCPViewModel
  var showsHistory = true
  @State private var copiedSummary: String?
  @State private var direct = DirectPairingDraft()
  @State private var expanded = false
  @State private var preparing = false
  @State private var copyIssue: String?
  @State private var copyTask: Task<Void, Never>?

  private var mcpEndpointURLString: String {
    let host = mcpVM.activeEndpointResolution.apiOrigin.host ?? "api.mac-relay.com"
    if host.hasPrefix("staging-") {
      return "https://staging-mcp.mac-relay.com/mcp"
    }
    if host == "127.0.0.1" || host == "localhost" {
      return mcpVM.activeEndpointResolution.apiOrigin.absoluteString + "/mcp"
    }
    return "https://mcp.mac-relay.com/mcp"
  }

  private var docsURLString: String {
    let base =
      mcpEndpointURLString.hasSuffix("/mcp")
      ? String(mcpEndpointURLString.dropLast(4))
      : mcpEndpointURLString
    guard let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
    else { return "\(base)/docs" }
    return "\(base)/docs?v=\(version)"
  }

  private var pairingSession: (URL, String?, String?, Date?) {
    (
      mcpVM.activeEndpointResolution.apiOrigin, mcpVM.cloudState.deviceId,
      mcpVM.remoteStatus?.licenseId, mcpVM.activeTrialExpiresAt
    )
  }

  private var secondsRemaining: Int {
    guard let request = mcpVM.activePairingRequest else { return 0 }
    let deadline = AssistantSetupPrompt.setupDeadline(
      request, trialEndsAt: mcpVM.activeTrialExpiresAt)
    return min(mcpVM.pairingSecondsRemaining, max(0, Int(ceil(deadline.timeIntervalSinceNow))))
  }

  private var availability: CloudPromptAvailability { mcpVM.cloudPromptAvailability }

  private var needsPermission: Bool {
    availability.isConnected && mcpVM.policy.supportedRemoteSources.isEmpty && !direct.allowsMail
  }

  private func generateAndCopyPrompt() {
    guard !preparing, !mcpVM.isTornDown else { return }
    let board = NSPasteboard.general
    let expected = board.changeCount
    copiedSummary = nil
    copyIssue = nil
    guard availability.isConnected && !needsPermission else {
      let help = AssistantSetupPrompt.instructions(
        for: availability, needsPermission: needsPermission)
      let ok = PairingClipboard.copy(
        help, into: board, expected: expected, expires: Date().addingTimeInterval(600))
      copyIssue =
        ok ? "Setup instructions copied without a code." : "Clipboard changed. Copy again."
      return
    }
    guard !mcpVM.isCloudBusy, !mcpVM.cloudAccessSync.busy else { return }
    let selection = direct
    let session = pairingSession
    let policy = mcpVM.policy
    preparing = true
    copyTask = Task { @MainActor in
      defer { preparing = false }
      guard !Task.isCancelled, !mcpVM.isTornDown, session == pairingSession,
        selection == direct, availability.isConnected, policy == mcpVM.policy
      else { return }
      let request = await mcpVM.issuePairingCode(directAccess: selection.access)
      guard !Task.isCancelled, !mcpVM.isTornDown else { return }
      guard session == pairingSession, availability.isConnected, !mcpVM.cloudAccessSync.busy,
        selection == direct, policy == mcpVM.policy
      else {
        copyIssue = "The connection or permissions changed. Review them and copy again."
        return
      }
      guard let request, mcpVM.activePairingRequest == request,
        let prompt = AssistantSetupPrompt.make(
          endpoint: mcpEndpointURLString, docs: docsURLString, request: request,
          trialEndsAt: mcpVM.activeTrialExpiresAt)
      else {
        copyIssue = "No code was copied. Check your connection, then choose Copy AI Prompt again."
        return
      }
      let copied = PairingClipboard.copy(
        prompt, into: board, expected: expected,
        expires: AssistantSetupPrompt.setupDeadline(
          request, trialEndsAt: mcpVM.activeTrialExpiresAt))
      if copied {
        copiedSummary = direct.finishCopy()
        expanded = false
      } else {
        copyIssue = "Clipboard changed. Copy the prompt again."
      }
    }
  }

  private func resetDraft() {
    copyTask?.cancel()
    direct = DirectPairingDraft()
    expanded = false
    copiedSummary = nil
    copyIssue = nil
  }

  var body: some View {
    CloudPromptCard(
      availability: availability, policy: mcpVM.policy, endpoint: mcpEndpointURLString,
      direct: Binding(
        get: { direct },
        set: { value in
          direct = value
          copiedSummary = nil
          copyIssue = nil
        }),
      expanded: $expanded,
      preparing: preparing, busy: mcpVM.isCloudBusy || mcpVM.cloudAccessSync.busy,
      secondsRemaining: secondsRemaining, copiedSummary: copiedSummary,
      copyIssue: copyIssue, generateAndCopyPrompt: generateAndCopyPrompt,
      startAnother: resetDraft
    ) {
      history
    }
    .onChange(of: mcpVM.policy) { old, policy in
      direct.reconcile(policy)
      if copiedSummary != nil && DirectPairingDraft.limitsChanged(from: old, to: policy) {
        copiedSummary = nil
        copyIssue = "Cloud permissions changed. Review them and copy again."
      }
    }
    .onChange(of: secondsRemaining > 0) { _, active in
      if !active && copiedSummary != nil { resetDraft() }
    }
    .onChange(of: mcpVM.cloudState.deviceId) { _, _ in resetDraft() }
    .onChange(of: mcpVM.activeEndpointResolution.apiOrigin) { _, _ in resetDraft() }
    .onChange(of: mcpVM.remoteStatus?.licenseId) { _, _ in resetDraft() }
    .onChange(of: availability) { _, _ in resetDraft() }
    .onDisappear { resetDraft() }
  }

  @ViewBuilder private var history: some View {
    if showsHistory && !mcpVM.cloudState.pairingAuditLog.isEmpty {
      Divider()

      DisclosureGroup("Connection history") {

        ForEach(mcpVM.cloudState.pairingAuditLog) { entry in
          let liveGrant = mcpVM.grants.first {
            $0.grantId == entry.id && $0.deviceId == mcpVM.cloudState.deviceId
              && entry.revokedAtEpoch == nil
          }
          let access = liveGrant.map { mcpVM.assistantAccess(for: $0) }
          let isStillActive = access?.canEdit == true
          HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
              HStack(spacing: 6) {
                Text("…\(entry.id.suffix(8))")
                  .font(.caption.monospaced().weight(.semibold))
                  .textSelection(.enabled)
                RelayPill(
                  text: access?.badge(bridge: "Active") ?? "Ended",
                  tint: access?.state == .ready ? .green : .secondary
                )
                Text(entry.origin)
                  .font(.caption)
                  .foregroundStyle(.secondary)
                  .lineLimit(1)
              }
              let pairedDate = Date(timeIntervalSince1970: TimeInterval(entry.pairedAtEpoch))
              let sourcesText = isStillActive ? access?.summary ?? "" : "Access ended"
              Text(
                "Paired \(pairedDate.formatted(date: .abbreviated, time: .shortened)) • \(sourcesText)"
              )
              .font(.caption2)
              .foregroundStyle(.secondary)
            }
            Spacer()
            if isStillActive, let liveGrant {
              NavigationLink("Review…", value: EditorTarget(.cloudBridge, liveGrant.grantId))
            }
          }
          .padding(8)
          .background(
            Color(nsColor: .windowBackgroundColor).opacity(0.45),
            in: RoundedRectangle(cornerRadius: 6)
          )
        }
      }
    }

  }
}

struct CloudPromptCard<History: View>: View {
  let availability: CloudPromptAvailability
  let policy: MCPPolicySnapshot
  let endpoint: String
  @Binding var direct: DirectPairingDraft
  @Binding var expanded: Bool
  let preparing: Bool
  let busy: Bool
  let secondsRemaining: Int
  let copiedSummary: String?
  let copyIssue: String?
  let generateAndCopyPrompt: () -> Void
  let startAnother: () -> Void
  @ViewBuilder let history: () -> History

  private var needsPermission: Bool {
    availability.isConnected && policy.supportedRemoteSources.isEmpty && !direct.allowsMail
  }

  private var subtitle: String {
    if copiedSummary != nil && secondsRemaining > 0 {
      return "Paste into the assistant you want to connect. Its secure sign-in keeps it connected."
    }
    if needsPermission {
      return
        "To include a code, choose a source in Cloud permissions or allow assistant messaging below."
    }
    switch availability {
    case .connected:
      return "Paste the prompt into one assistant. It includes a one-time code to connect this Mac."
    case .disconnected:
      return "Cloud Bridge is offline. Copy setup help now or reconnect for a one-time code."
    case .inactive:
      return "Copy setup help for free Local MCP or optional Cloud Bridge. No code is needed yet."
    case .preview:
      return "Preview mode provides setup help without a live pairing code."
    }
  }

  var body: some View {
    RelayCard(
      title: "Connect an assistant", subtitle: subtitle, systemImage: "person.badge.key",
      tint: .orange
    ) {
      VStack(alignment: .leading, spacing: 12) {
        if let copiedSummary, secondsRemaining > 0 {
          let remaining = secondsRemaining
          Label(
            "Prompt copied · Use once within \(remaining / 60):\(String(format: "%02d", remaining % 60))",
            systemImage: "checkmark.circle"
          ).monospacedDigit()
          Text(copiedSummary).font(.callout).foregroundStyle(.secondary)
          Button("Set up another assistant", action: startAnother)
        } else {
          if availability.isConnected {
            DirectPairingPicker(policy: policy, draft: $direct, expanded: $expanded)
              .disabled(preparing || busy)
          }
          Button(action: generateAndCopyPrompt) {
            Label(preparing ? "Preparing…" : "Copy AI Prompt", systemImage: "sparkles")
          }
          .buttonStyle(.borderedProminent)
          .disabled(preparing || (availability.isConnected && !needsPermission && busy))
          if let copyIssue {
            Text(copyIssue).foregroundStyle(.secondary)
          }
          if availability.isConnected {
            Text(endpoint).font(.caption.monospaced()).textSelection(.enabled)
              .foregroundStyle(.secondary)
          }
        }
        history()
      }
    }
  }
}
