import AppKit
import RelayMCP
import RelayReadModel
import SwiftUI

struct CloudPairingAndGrantsCard: View {
  @ObservedObject var mcpVM: RelayMCPViewModel
  var showsHistory = true
  @State private var copied = false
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

  private var prerequisite: String? {
    if let end = mcpVM.activeTrialExpiresAt, end <= Date() { return "This test drive has ended." }
    if !mcpVM.isCloudDeviceBound { return "Activate Cloud Bridge on this Mac first." }
    if !mcpVM.cloudState.cloudBridgeEnabled { return "Turn on Cloud Bridge first." }
    if mcpVM.policy.supportedRemoteSources.isEmpty {
      return "Choose a source in Cloud permissions first."
    }
    return nil
  }

  private func generateAndCopyPrompt() {
    guard !preparing, !mcpVM.isCloudBusy, prerequisite == nil else { return }
    preparing = true
    copied = false
    copyIssue = nil
    let session = pairingSession
    let board = NSPasteboard.general
    let expected = board.changeCount
    copyTask = Task { @MainActor in
      defer { preparing = false }
      guard !Task.isCancelled, !mcpVM.isTornDown, session == pairingSession, prerequisite == nil,
        let request = await mcpVM.issuePairingCode(), !Task.isCancelled, !mcpVM.isTornDown,
        session == pairingSession,
        mcpVM.activePairingRequest == request, prerequisite == nil,
        let prompt = AssistantSetupPrompt.make(
          endpoint: mcpEndpointURLString, docs: docsURLString, request: request,
          trialEndsAt: mcpVM.activeTrialExpiresAt)
      else {
        if !Task.isCancelled { copyIssue = "Prompt wasn’t copied. Try again." }
        return
      }
      copied = PairingClipboard.copy(
        prompt, into: board, expected: expected,
        expires: AssistantSetupPrompt.setupDeadline(
          request, trialEndsAt: mcpVM.activeTrialExpiresAt))
      if !copied { copyIssue = "Clipboard changed. Copy the prompt again." }
    }
  }

  var body: some View {
    RelayCard(
      title: "Connect an assistant",
      subtitle:
        "Paste the prompt only into the assistant you want to connect. "
        + "If the browser asks for a code, use the one in the prompt.",
      systemImage: "person.badge.key",
      tint: .orange
    ) {
      VStack(alignment: .leading, spacing: 12) {
        Text(AssistantSetupPrompt.directAccessSummary(mcpVM.policy))
          .font(.callout).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
        Text(AssistantSetupPrompt.directLifetime(trialEndsAt: mcpVM.activeTrialExpiresAt))
          .font(.caption).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
        let remaining = secondsRemaining
        HStack {
          Button(action: generateAndCopyPrompt) {
            Label(preparing ? "Preparing…" : "Copy AI Prompt", systemImage: "sparkles")
          }
          .buttonStyle(.borderedProminent)
          .disabled(preparing || mcpVM.isCloudBusy || prerequisite != nil)
          if let message = prerequisite ?? copyIssue {
            Text(message).foregroundStyle(.secondary)
          } else if copied && remaining > 0 {
            Text(
              "Copied · Start setup within \(remaining / 60):\(String(format: "%02d", remaining % 60))"
            )
            .monospacedDigit().foregroundStyle(.secondary)
          }
        }
        .onDisappear { copyTask?.cancel() }
        Text(mcpEndpointURLString).font(.caption.monospaced()).textSelection(.enabled)
          .foregroundStyle(.secondary)
        if let request = mcpVM.activePairingRequest, !request.requestId.isEmpty,
          remaining > 0
        {
          HStack {
            Text(request.origin)
            Spacer()
            Button("Deny") { Task { await mcpVM.confirmActivePairing(request, approved: false) } }
            Button("Approve") { Task { await mcpVM.confirmActivePairing(request, approved: true) } }
          }.disabled(mcpVM.isCloudBusy)
        }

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
  }
}
