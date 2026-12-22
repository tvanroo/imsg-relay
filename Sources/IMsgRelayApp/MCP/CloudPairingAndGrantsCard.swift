import AppKit
import RelayMCP
import RelayReadModel
import SwiftUI

struct CloudPairingAndGrantsCard: View {
  @ObservedObject var mcpVM: RelayMCPViewModel
  var showsHistory = true
  @State private var destination = SetupDestination.general
  @State private var copiedSummary: String?
  @State private var direct = DirectPairingDraft()
  @State private var expanded = false
  @State private var preparing = false
  @State private var link: BrowserSetup?
  @State private var copiedURL = false
  @State private var instructionsOnly = false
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

  private func copySetup(urlOnly: Bool, exchangeOnly: Bool = false) {
    guard !preparing, !mcpVM.isTornDown else { return }
    let board = NSPasteboard.general
    let expected = board.changeCount
    copyIssue = nil
    instructionsOnly = false
    let current = availability
    let endpoint = mcpEndpointURLString
    let live = current.isConnected && !needsPermission
    guard current != .preview, BrowserSetup.supports(endpoint) else {
      let help = AssistantSetupPrompt.instructions(for: current, needsPermission: needsPermission)
      instructionsOnly = PairingClipboard.copy(
        help, into: board, expected: expected, expires: Date().addingTimeInterval(600))
      if urlOnly && live {
        _ = direct.finishCopy()
        copiedSummary = "Review access on this Mac, then finish in your browser."
        expanded = false
      } else if !instructionsOnly {
        copyIssue = "Clipboard changed. Copy again."
      }
      return
    }
    let selection = direct
    let session = pairingSession
    let policy = mcpVM.policy
    preparing = true
    copyTask = Task { @MainActor in
      defer { preparing = false }
      guard !Task.isCancelled else { return }
      let access =
        !exchangeOnly
        ? CloudDirectAccess(
          sources: [], preview: false,
          assistantSend: selection.access.assistantSend,
          assistantReceive: selection.access.assistantReceive)
        : selection.access
      let request = live ? await mcpVM.issuePairingCode(directAccess: access) : nil
      guard !Task.isCancelled, !mcpVM.isTornDown else { return }
      guard !live || request != nil else {
        copyIssue = "Check Cloud Bridge and try copying again."
        return
      }
      let setup =
        exchangeOnly ? nil : try? await BrowserSetup.create(endpoint: endpoint, request: request)
      guard !Task.isCancelled, !mcpVM.isTornDown else { return }
      guard session == pairingSession, current == availability, !mcpVM.cloudAccessSync.busy,
        selection == direct, policy == mcpVM.policy, !live || mcpVM.activePairingRequest == request
      else {
        copyIssue = "The connection or permissions changed. Review them and copy again."
        return
      }
      if setup == nil && (urlOnly || (live && !exchangeOnly)) {
        copyIssue = "Couldn’t create a setup URL. Retry or use Advanced → Local access on this Mac."
        return
      }
      let text: String?
      if destination != .general, let setup {
        text = destination.payload(for: setup)
      } else if urlOnly {
        text = setup?.address
      } else if let request {
        text = AssistantSetupPrompt.make(
          endpoint: endpoint, docs: docsURLString, request: request,
          trialEndsAt: mcpVM.activeTrialExpiresAt, link: setup)
      } else if let setup {
        text = AssistantSetupPrompt.waiting(
          for: setup, availability: current, needsPermission: needsPermission)
      } else {
        text = AssistantSetupPrompt.instructions(for: current, needsPermission: needsPermission)
      }
      let limit =
        request.map {
          AssistantSetupPrompt.setupDeadline($0, trialEndsAt: mcpVM.activeTrialExpiresAt)
        }
        ?? Date().addingTimeInterval(600)
      guard let text,
        PairingClipboard.copy(
          text, into: board, expected: expected, expires: min(limit, setup?.expires ?? limit))
      else {
        copyIssue = "Nothing copied. Try again."
        return
      }
      mcpVM.setupWatcher.cancel()
      if let setup {
        if live { mcpVM.bindPairingDraft(selection, to: setup) }
        mcpVM.setupWatcher.start(setup, model: mcpVM, draft: selection)
      }
      link = setup
      copiedURL = urlOnly
      instructionsOnly = !live && setup == nil
      if setup != nil && live {
        _ = direct.finishCopy()
        copiedSummary = "Approve access in Mac Relay. Then press Connect in your browser."
        expanded = false
      } else if !instructionsOnly {
        if live {
          let directSummary = direct.finishCopy()
          copiedSummary =
            "Review access on this Mac, then finish in your browser. "
            + "For direct setup only · " + directSummary
        } else {
          copiedSummary = "Check this Mac to finish connecting. Nothing is shared yet."
        }
        expanded = false
      }
    }
  }

  private func copyAddress() {
    guard let link else { return }
    let board = NSPasteboard.general
    guard
      PairingClipboard.copy(
        destination.payload(for: link) ?? link.address, into: board, expected: board.changeCount,
        expires: link.expires)
    else {
      copyIssue = "Copy a fresh setup URL."
      return
    }
    copiedURL = true
    copyIssue = nil
  }

  private func resetDraft() {
    copyTask?.cancel()
    link = nil
    copiedURL = false
    instructionsOnly = false
    direct = DirectPairingDraft()
    expanded = false
    copiedSummary = nil
    copyIssue = nil
  }

  private func card(at date: Date) -> some View {
    let pending = link?.requiresActivation == true
    let remaining = link.map { max(0, Int(ceil($0.expires.timeIntervalSince(date)))) }
    let seconds = pending ? (remaining ?? 0) : min(secondsRemaining, remaining ?? secondsRemaining)
    var copyLink: (() -> Void)?
    if availability != .preview && BrowserSetup.supports(mcpEndpointURLString) {
      copyLink = { copySetup(urlOnly: true) }
    }
    var recopy: (() -> Void)?
    if link != nil { recopy = { copyAddress() } }
    var liveDirectCopy: (() -> Void)?
    if availability.isConnected {
      liveDirectCopy = { copySetup(urlOnly: false, exchangeOnly: true) }
    }
    return CloudPromptCard(
      availability: availability, policy: mcpVM.policy,
      direct: Binding(
        get: { direct },
        set: { value in
          direct = value
          copiedSummary = nil
          copyIssue = nil
        }),
      expanded: $expanded,
      preparing: preparing, busy: mcpVM.isCloudBusy || mcpVM.cloudAccessSync.busy,
      secondsRemaining: seconds, copiedSummary: copiedSummary,
      copyIssue: copyIssue, copiedURL: copiedURL, instructionsOnly: instructionsOnly,
      destination: $destination, copyDirect: liveDirectCopy, copyURL: copyLink,
      copyExistingURL: recopy,
      generateAndCopyPrompt: { copySetup(urlOnly: false) },
      startAnother: {
        if link == mcpVM.setupWatcher.link { mcpVM.setupWatcher.cancel() }
        resetDraft()
      }, history: { history }
    )
  }

  var body: some View {
    TimelineView(.periodic(from: .now, by: 1)) { context in
      if availability.isConnected && !needsPermission {
        Button("Enter assistant code…") { mcpVM.chooseForAssistant(nil) }
          .disabled(preparing || mcpVM.isCloudBusy || mcpVM.incomingReview != nil)
      }
      card(at: context.date)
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
    .onChange(of: mcpVM.activeEndpointResolution.apiOrigin) { _, _ in
      mcpVM.setupWatcher.cancel()
      resetDraft()
    }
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
  @Binding var direct: DirectPairingDraft
  @Binding var expanded: Bool
  let preparing: Bool
  let busy: Bool
  let secondsRemaining: Int
  let copiedSummary: String?
  let copyIssue: String?
  var copiedURL = false
  var instructionsOnly = false
  var destination: Binding<SetupDestination> = .constant(.general)
  var copyDirect: (() -> Void)?
  var copyURL: (() -> Void)?
  var copyExistingURL: (() -> Void)?
  let generateAndCopyPrompt: () -> Void
  let startAnother: () -> Void
  @ViewBuilder let history: () -> History

  private var needsPermission: Bool {
    availability.isConnected && policy.supportedRemoteSources.isEmpty && !direct.allowsMail
  }

  private var subtitle: String {
    if destination.wrappedValue != .general, copyURL != nil {
      switch availability {
      case .inactive:
        return
          "Remote access needs Cloud Bridge. You can start a test drive when prompted on this Mac."
      case .disconnected: return "Reconnect Cloud Bridge on this Mac to finish setup."
      default:
        return "Open the setup guide or use the one-time link below. Keep Mac Relay open."
      }
    }
    if copiedSummary != nil && secondsRemaining > 0 {
      return copiedURL
        ? "Paste into your assistant’s Server URL field. Keep Mac Relay open."
        : "Paste into the assistant you want to connect. Keep Mac Relay open."
    }
    if needsPermission {
      return
        "Copy a setup link now. Choose what to share on this Mac when your assistant connects."
    }
    switch availability {
    case .connected:
      return "Start with the guide or use a one-time prompt. Review access on this Mac."
    case .disconnected:
      return "Paste the prompt into your assistant. Reconnect Cloud Bridge only for remote access."
    case .inactive:
      return
        "Paste the prompt into your assistant. Only remote setup needs Cloud Bridge or a 90-minute test drive."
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
        let active = copiedSummary != nil && secondsRemaining > 0
        if let copyURL {
          Picker("Assistant", selection: destination) {
            ForEach(SetupDestination.allCases, id: \.self) { option in
              Text(option.rawValue).tag(option)
            }
          }
          .disabled(preparing || busy || active)
          if !active && !preparing {
            AssistantGuideLink(destination: destination.wrappedValue)
          }
          if destination.wrappedValue != .general {
            GuidedAssistantSetup(
              destination: destination.wrappedValue, copied: active && copyIssue == nil,
              preparing: preparing || busy,
              copy: active ? (copyExistingURL ?? copyURL) : copyURL
            )
            .id(destination.wrappedValue)
            if let copyIssue { Text(copyIssue).foregroundStyle(.orange) }
            if active {
              Text(
                "Start setup within \(secondsRemaining / 60):\(String(format: "%02d", secondsRemaining % 60))"
              )
              .monospacedDigit()
              Button("Start over", action: startAnother)
            }
          }
        }
        if destination.wrappedValue == .general || copyURL == nil {
          generalActions
        }
        history()
      }
    }
  }

  @ViewBuilder private var generalActions: some View {
    if let copiedSummary, secondsRemaining > 0 {
      let remaining = secondsRemaining
      ClipboardNotice(
        message: copiedURL
          ? "MCP URL copied to the clipboard" : "AI prompt copied to the clipboard")
      Text("Start setup within \(remaining / 60):\(String(format: "%02d", remaining % 60))")
        .monospacedDigit().foregroundStyle(.secondary)
      if let copyIssue { Text(copyIssue).foregroundStyle(.orange) }
      Text(copiedSummary).font(.callout).foregroundStyle(.secondary)
      HStack {
        if let copyExistingURL { Button("Copy MCP URL", action: copyExistingURL) }
        Button("Start over", action: startAnother)
      }
    } else {
      HStack {
        Button(action: generateAndCopyPrompt) {
          Label(preparing ? "Preparing…" : "Copy AI Prompt", systemImage: "sparkles")
        }
        .buttonStyle(.borderedProminent)
        if let copyURL { Button("Copy MCP URL", action: copyURL) }
      }
      .disabled(preparing || busy)
      if instructionsOnly {
        ClipboardNotice(message: "Setup instructions copied to the clipboard without a code")
      }
      if let copyIssue {
        Text(copyIssue).foregroundStyle(.secondary)
      }
      if copyURL != nil {
        Text(
          "Use Copy MCP URL if your assistant asks for a server URL. Choose OAuth."
        )
        .font(.callout).foregroundStyle(.secondary)
      }
    }
    if let copy = copiedSummary != nil && secondsRemaining > 0 ? copyExistingURL : copyURL {
      DisclosureGroup("Set up Dot or ChatGPT") {
        DotSetupFields(copyServerURL: copy, preparing: preparing || busy)
          .padding(.top, 6)
      }
    }
    if let copyDirect, copiedSummary == nil || secondsRemaining == 0 {
      DisclosureGroup("Advanced · Private code exchange") {
        Text(
          "Only for clients with built-in private exchange. For OAuth, approve access on this Mac."
        )
        DirectPairingPicker(policy: policy, draft: $direct, expanded: $expanded)
        Button("Copy private exchange prompt", action: copyDirect)
          .disabled(needsPermission)
      }.disabled(preparing || busy)
    }
  }
}

struct ClipboardNotice: View {
  let message: String
  var body: some View {
    Label {
      Text(message).foregroundStyle(.primary)
    } icon: {
      Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
    }
    .font(.headline)
    .padding(.horizontal, 12).padding(.vertical, 8)
    .background(.green.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
    .onChange(of: message, initial: true) { _, value in
      AccessibilityNotification.Announcement(value).post()
    }
  }
}
