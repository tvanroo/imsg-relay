import AppKit
import RelayMCP
import RelayReadModel
import SwiftUI

struct CloudBridgeView: View {
  @ObservedObject var vm: RelayViewModel
  @ObservedObject var mcpVM: RelayMCPViewModel
  @State private var showEnvironmentCard: Bool = false

  var body: some View {
    RelayPageContainer {
      RelayPageHeader(
        title: "Cloud Bridge",
        subtitle: "Optional encrypted remote relay for Claude.ai, ChatGPT, and mobile AI clients."
      ) {
        HStack(spacing: 8) {
          if !mcpVM.isCloudDeviceBound {
            Button("Buy License") {
              mcpVM.openExternalURL(mcpVM.activePricingURL)
            }
            .buttonStyle(.borderedProminent)
          }
          Button("Manage") {
            mcpVM.openManageAccount()
          }
          if mcpVM.isCloudDeviceBound {
            Button("Refresh") {
              Task { await mcpVM.refreshAll(from: vm) }
            }
            .buttonStyle(.borderedProminent)
          } else {
            Button("Refresh") {
              Task { await mcpVM.refreshAll(from: vm) }
            }
          }
        }
      }

      if mcpVM.isUsingMockCloudClient {
        CloudPreviewBanner(mcpVM: mcpVM)
      }

      if let status = mcpVM.cloudStatusMessage {
        CloudBanner(message: status, tint: .green, icon: "checkmark.circle.fill") {
          mcpVM.cloudStatusMessage = nil
        }
      }

      if let error = mcpVM.cloudErrorMessage {
        CloudBanner(message: error, tint: .red, icon: "exclamationmark.triangle.fill") {
          mcpVM.cloudErrorMessage = nil
        }
      }

      if let trialExpiresAt = mcpVM.activeTrialExpiresAt, mcpVM.isCloudTrialActive {
        CloudTrialActiveBanner(expiresAt: trialExpiresAt, mcpVM: mcpVM)
      }

      if !mcpVM.isCloudDeviceBound {
        CloudGetStartedCard(mcpVM: mcpVM)
      }

      if let incoming = mcpVM.incomingPairRequest {
        CloudIncomingPairRequestCard(request: incoming, mcpVM: mcpVM)
      }

      CloudActivationCard(mcpVM: mcpVM)
      CloudStatusAndSlotsCard(mcpVM: mcpVM)
      CloudRemoteConsentCard(mcpVM: mcpVM)
      CloudPairingAndGrantsCard(mcpVM: mcpVM)
      CloudKeepAwakeCard(mcpVM: mcpVM)

      DisclosureGroup("Advanced: Cloud Bridge Environment & Endpoint", isExpanded: $showEnvironmentCard) {
        CloudEnvironmentCard(mcpVM: mcpVM)
          .padding(.top, 8)
      }
      .font(.caption.weight(.medium))
      .foregroundStyle(.secondary)
      .padding(.horizontal, 4)
    }
    .onAppear {
      if mcpVM.cloudBridgeEnvironment != .production || !mcpVM.customEndpointURLInput.isEmpty {
        showEnvironmentCard = true
      }
    }
    .task {
      await mcpVM.refreshAll(from: vm)
    }
  }
}

private struct CloudGetStartedCard: View {
  @ObservedObject var mcpVM: RelayMCPViewModel

  var body: some View {
    RelayCard(
      title: "Get Mac Relay Cloud",
      subtitle:
        "Connect Claude.ai, ChatGPT, Dot, and mobile AI clients to this Mac over an encrypted, zero-storage bridge.",
      systemImage: "cloud.fill",
      tint: .teal
    ) {
      VStack(alignment: .leading, spacing: 12) {
        Text(
          "Includes up to 3 active Macs, per-source remote opt-in, and instant one-click revocation. $5/month or $49/year — cancel anytime with automatic prorated refunds."
        )
        .font(.subheadline)
        .foregroundStyle(.secondary)

        HStack(spacing: 10) {
          Button {
            mcpVM.openExternalURL(mcpVM.activePricingURL)
          } label: {
            Label("Buy License ($5/mo or $49/yr)", systemImage: "cart.fill")
          }
          .buttonStyle(.borderedProminent)

          Button {
            Task { await mcpVM.startCloudTrial() }
          } label: {
            Label(
              mcpVM.isCloudBusy ? "Starting Test Drive…" : "Try Free for 90 Minutes",
              systemImage: "timer"
            )
          }
          .buttonStyle(.bordered)
          .disabled(mcpVM.isCloudBusy)

          Button {
            mcpVM.openExternalURL(mcpVM.activeRecoverURL)
          } label: {
            Label("Recover Key", systemImage: "envelope.badge.shield.half.filled")
          }
          .buttonStyle(.link)

          Spacer()
        }

        Text(
          "No signup required for the 90-minute test drive. When it expires, all temporary OAuth grants and remote source opt-ins are automatically deactivated."
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }
    }
  }
}

private struct CloudTrialActiveBanner: View {
  let expiresAt: Date
  @ObservedObject var mcpVM: RelayMCPViewModel

  var body: some View {
    HStack(spacing: 12) {
      RelayIconBadge(systemImage: "timer", tint: .orange, size: 30)
      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 6) {
          Text("90-Minute Free Test Drive")
            .font(.subheadline.weight(.semibold))
          Text("· ends \(expiresAt, style: .relative)")
            .font(.caption.weight(.medium))
            .foregroundStyle(.orange)
        }
        Text(
          "All temporary OAuth grants and remote source opt-ins automatically deactivate when the timer ends."
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }
      Spacer()
      Button("Buy License ($5/mo)") {
        mcpVM.openExternalURL(mcpVM.activePricingURL)
      }
      .buttonStyle(.borderedProminent)
      .controlSize(.small)

      Button("End Test Drive") {
        Task { await mcpVM.endCloudTrial(expired: false) }
      }
      .buttonStyle(.bordered)
      .controlSize(.small)
      .disabled(mcpVM.isCloudBusy)
    }
    .padding(12)
    .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
    .overlay(
      RoundedRectangle(cornerRadius: 10)
        .stroke(Color.orange.opacity(0.35), lineWidth: 1)
    )
  }
}

private struct CloudPreviewBanner: View {
  @ObservedObject var mcpVM: RelayMCPViewModel

  var body: some View {
    HStack(spacing: 10) {
      RelayIconBadge(systemImage: "flask", tint: .purple, size: 28)
      VStack(alignment: .leading, spacing: 2) {
        Text("Local Preview Sandbox Mode")
          .font(.caption.weight(.semibold))
        Text(
          "Using local sandbox Cloud Bridge backend. Demo license: \(RelayMCPViewModel.previewDemoLicenseCode)"
        )
        .font(.caption2)
        .foregroundStyle(.secondary)
      }
      Spacer()
      Button("Use Demo Code") {
        mcpVM.licenseCodeInput = RelayMCPViewModel.previewDemoLicenseCode
      }
      .controlSize(.small)
    }
    .padding(12)
    .background(Color.purple.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
  }
}

private struct CloudActivationCard: View {
  @ObservedObject var mcpVM: RelayMCPViewModel

  var body: some View {
    RelayCard(
      title: "License & Device Activation",
      subtitle:
        "Bind this Mac using a MRLY-XXXX-XXXX-XXXX-XXXX license code or browser activation link.",
      systemImage: "key.fill",
      tint: .blue
    ) {
      VStack(alignment: .leading, spacing: 12) {
        HStack(spacing: 8) {
          TextField("MRLY-XXXX-XXXX-XXXX-XXXX", text: $mcpVM.licenseCodeInput)
            .textFieldStyle(.roundedBorder)
            .font(.body.monospaced())
            .accessibilityLabel("License code input")

          Picker("Slot", selection: $mcpVM.selectedActivationSlot) {
            Text("Auto Slot").tag(Int?.none)
            ForEach(1...3, id: \.self) { slot in
              Text("Slot \(slot)").tag(Int?.some(slot))
            }
          }
          .frame(width: 115)

          Button(mcpVM.isCloudBusy ? "Activating…" : "Activate") {
            Task { await mcpVM.activateWithLicenseCode() }
          }
          .buttonStyle(.borderedProminent)
          .disabled(mcpVM.isCloudBusy)
        }

        if let pending = mcpVM.pendingDeepLinkActivation {
          HStack(spacing: 8) {
            RelayPill(text: "Pending URL Ticket", tint: .orange)
            Text(pending.maskedTicketPreview)
              .font(.caption.monospaced())
            Spacer()
            Button("Confirm") {
              Task { await mcpVM.confirmPendingDeepLinkActivation() }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
          }
        }

        HStack(spacing: 12) {
          if let masked = mcpVM.cloudState.maskedCode {
            RelayPill(text: "Bound: \(masked)", tint: .green)
          }
          Spacer()
          Button("View Pricing") {
            mcpVM.openExternalURL(mcpVM.activePricingURL)
          }
          .buttonStyle(.link)
          .font(.caption)

          Button("Manage Account (/manage)") {
            mcpVM.openManageAccount()
          }
          .buttonStyle(.link)
          .font(.caption)
        }
      }
    }
  }
}

private struct CloudStatusAndSlotsCard: View {
  @ObservedObject var mcpVM: RelayMCPViewModel

  var body: some View {
    RelayCard(
      title: "Plan & 3 Mac Slots",
      subtitle: "Hardware-bound Ed25519 device identity in macOS Keychain.",
      systemImage: "laptopcomputer",
      tint: .indigo
    ) {
      VStack(alignment: .leading, spacing: 12) {
        HStack(spacing: 8) {
          let stateLabel =
            mcpVM.remoteStatus?.state.rawValue ?? mcpVM.cloudState.entitlementState?.rawValue
            ?? "unbound"
          let entitled = mcpVM.verifiedEntitlement?.isEntitled ?? false
          RelayPill(text: stateLabel.uppercased(), tint: entitled ? .green : .secondary)

          if let plan = mcpVM.remoteStatus?.plan ?? mcpVM.cloudState.plan {
            RelayPill(text: plan.rawValue, tint: .blue)
          }
          if mcpVM.verifiedEntitlement != nil {
            RelayPill(text: "JWT Verified", tint: .teal, systemImage: "checkmark.seal.fill")
          }
          RelayPill(
            text: mcpVM.tunnelState.displayLabel,
            tint: mcpVM.tunnelState.tintColor,
            systemImage: mcpVM.tunnelState.systemImage
          )
          Spacer()
          if let periodEnd = mcpVM.remoteStatus?.periodEnd {
            Text("Renews \(periodEnd.formatted(date: .abbreviated, time: .omitted))")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }

        if let graceEnd = mcpVM.remoteStatus?.graceEnd {
          Text("Grace period ends \(graceEnd, style: .relative)")
            .font(.caption.weight(.medium))
            .foregroundStyle(.orange)
        }

        Toggle(
          "Enable Cloud Bridge Tunnel",
          isOn: Binding(
            get: { mcpVM.cloudState.cloudBridgeEnabled },
            set: { mcpVM.setCloudBridgeEnabled($0) }
          )
        )
        .disabled(mcpVM.cloudState.deviceId == nil)

        HStack(spacing: 10) {
          ForEach(1...3, id: \.self) { slotNumber in
            SlotCard(
              slotNumber: slotNumber,
              summary: mcpVM.slots.first(where: { $0.slot == slotNumber }),
              isBusy: mcpVM.isCloudBusy
            ) { summary in
              Task { await mcpVM.unbindSlot(summary) }
            }
          }
        }
      }
    }
  }
}

private struct SlotCard: View {
  let slotNumber: Int
  let summary: CloudSlotSummary?
  let isBusy: Bool
  let onUnbind: (CloudSlotSummary) -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Text("Slot \(slotNumber)")
          .font(.subheadline.weight(.semibold))
        Spacer()
        if let summary {
          RelayPill(
            text: summary.isCurrentDevice ? "This Mac" : "Occupied",
            tint: summary.isCurrentDevice ? .green : .blue
          )
        } else {
          RelayPill(text: "Open", tint: .gray)
        }
      }

      if let summary {
        Text(summary.deviceId)
          .font(.caption2.monospaced())
          .foregroundStyle(.secondary)
          .lineLimit(1)
        Text("\(summary.remoteSources.count) cloud sources")
          .font(.caption2)
          .foregroundStyle(.secondary)
        Spacer(minLength: 4)
        Button("Unbind") {
          onUnbind(summary)
        }
        .controlSize(.small)
        .disabled(isBusy)
      } else {
        Text("No Mac bound to this slot.")
          .font(.caption2)
          .foregroundStyle(.tertiary)
        Spacer(minLength: 4)
      }
    }
    .padding(10)
    .frame(maxWidth: .infinity, minHeight: 96, alignment: .topLeading)
    .background(
      Color(nsColor: .windowBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
  }
}

private struct CloudRemoteConsentCard: View {
  @ObservedObject var mcpVM: RelayMCPViewModel

  private var locallyApprovedSources: [MCPSource] {
    MCPSource.allCases.filter { mcpVM.policy.local.contains($0) }
  }

  private var canTogglePhotoPreview: Bool {
    (mcpVM.policy.local.contains(.photos) && mcpVM.policy.remote.contains(.photos))
      || (mcpVM.policy.local.contains(.immich) && mcpVM.policy.remote.contains(.immich))
  }

  var body: some View {
    RelayCard(
      title: "Remote Source Consent (Cloud Approved)",
      subtitle:
        "Only locally approved sources can be exposed remotely. Revoking locally immediately disables remote access.",
      systemImage: "lock.shield",
      tint: .teal
    ) {
      VStack(alignment: .leading, spacing: 10) {
        if locallyApprovedSources.isEmpty {
          Text("No sources are approved locally yet. Approve sources in Local MCP first.")
            .font(.caption)
            .foregroundStyle(.secondary)
        } else {
          ForEach(locallyApprovedSources, id: \.self) { source in
            HStack {
              Label(source.displayName, systemImage: source.systemImage)
                .font(.subheadline)
              Spacer()
              Toggle(
                "Cloud Approved",
                isOn: Binding(
                  get: { mcpVM.policy.remote.contains(source) },
                  set: { mcpVM.setRemoteSource(source, enabled: $0) }
                )
              )
              .labelsHidden()
              .toggleStyle(.switch)
              .accessibilityLabel("Approve \(source.displayName) for Cloud Bridge")
            }
          }
        }

        Divider()

        VStack(alignment: .leading, spacing: 4) {
          Toggle(
            "Allow Remote Photo Previews (downscaled JPEG, preserves EXIF & GPS)",
            isOn: Binding(
              get: { mcpVM.policy.photoPreviewAllowed },
              set: { mcpVM.setPhotoPreviewAllowed($0) }
            )
          )
          .disabled(!canTogglePhotoPreview && !mcpVM.policy.photoPreviewAllowed)

          Text(
            "Disclosure: Sends only explicitly requested still images as downscaled JPEGs (<= 500 KB) "
              + "with EXIF & GPS metadata preserved. Requires Photos approved locally & remotely."
          )
          .font(.caption2)
          .foregroundStyle(.secondary)
        }
      }
    }
  }
}

private struct CloudPairingAndGrantsCard: View {
  @ObservedObject var mcpVM: RelayMCPViewModel
  @State private var copiedLabel: String? = nil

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

  private var appMarketingVersion: String {
    Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.5"
  }

  private var docsURLString: String {
    let base = mcpEndpointURLString.hasSuffix("/mcp")
      ? String(mcpEndpointURLString.dropLast(4))
      : mcpEndpointURLString
    return "\(base)/docs?v=\(appMarketingVersion)"
  }

  private func buildAssistantPrompt(pairCode: String?) -> String {
    let activationStatus: String
    if !mcpVM.isCloudDeviceBound {
      activationStatus =
        "Not activated yet (guide me to click 'Try Free for 90 Minutes' or 'Buy License' in Mac Relay -> Cloud Bridge)"
    } else if mcpVM.isCloudTrialActive, let trialEnd = mcpVM.activeTrialExpiresAt {
      let minsLeft = max(1, Int(ceil(trialEnd.timeIntervalSinceNow / 60)))
      activationStatus = "Active (90-Minute Free Test Drive, ~\(minsLeft)m remaining)"
    } else {
      activationStatus = "Active (Licensed Mac Relay Cloud)"
    }

    let tunnelStatus: String
    switch mcpVM.tunnelState {
    case .connected:
      tunnelStatus = "Online (Tunnel Connected)"
    case .connecting:
      tunnelStatus = "Connecting (if MAC_OFFLINE, wait a few seconds and retry)"
    case .sleeping:
      tunnelStatus = "Sleeping (Mac is asleep)"
    case .disconnected, .stopped:
      tunnelStatus =
        mcpVM.cloudState.cloudBridgeEnabled
        ? "Disconnected (tunnel enabled; check Mac internet connectivity in Cloud Bridge)"
        : "Disabled (guide me to check 'Enable Cloud Bridge Tunnel' in Mac Relay -> Cloud Bridge)"
    }

    let remoteSourcesList = mcpVM.policy.remote.map(\.displayName).sorted()
    let sourcesLine: String
    if remoteSourcesList.isEmpty {
      let localList = mcpVM.policy.local.map(\.displayName).sorted()
      if localList.isEmpty {
        sourcesLine =
          "None enabled yet (guide me to enable sources in Mac Relay -> Local MCP, then toggle them ON in Cloud Bridge -> Remote Source Consent)"
      } else {
        sourcesLine =
          "None enabled for remote yet (locally enabled: \(localList.joined(separator: ", ")); guide me to toggle them ON in Cloud Bridge -> Remote Source Consent)"
      }
    } else {
      sourcesLine = remoteSourcesList.joined(separator: ", ")
    }

    let photoPreviewLine =
      ((mcpVM.policy.remote.contains(.photos) || mcpVM.policy.remote.contains(.immich))
        && mcpVM.policy.photoPreviewAllowed)
      ? "Enabled (EXIF & GPS preserved)"
      : "Disabled"

    let codeLine: String
    if let code = pairCode, mcpVM.pairingSecondsRemaining > 0 {
      let rem = formattedRemaining(mcpVM.pairingSecondsRemaining).lowercased()
      codeLine = """
        One-Time Pairing Token (single-use, \(rem)): \(code)
        - Direct connect (fastest): Send `Authorization: Bearer \(code)` on your first MCP request to \(mcpEndpointURLString) to pair and call tools immediately.
        - Or via OAuth 2.1 + PKCE: Auto-discover via /.well-known/oauth-protected-resource/mcp and have me enter `\(code)` on the authorization page, then click Approve Client in Mac Relay.
        """
    } else {
      codeLine =
        "Authentication: OAuth 2.1 + PKCE + Dynamic Client Registration (auto-discovered via /.well-known/oauth-protected-resource/mcp). Ask me for a fresh one-time pairing code when prompted."
    }

    let nextStepLine =
      (mcpVM.isCloudDeviceBound && mcpVM.tunnelState == .connected && !remoteSourcesList.isEmpty)
      ? "Once connected, call `sources_list` first to confirm access, then summarize my 5 most recent items from my approved source."
      : "First help me resolve any setup item marked disabled/not activated above using the exact Mac Relay UI labels from the Agent Docs, then connect and call `sources_list` to confirm access."

    return """
      Connect to my personal Mac Relay Cloud MCP server so you can read my approved Mac data on demand (read-only, zero cloud storage).

      App Version: Mac Relay v\(appMarketingVersion)
      Agent UI & API Docs (JSON, for you to read — do not link this raw JSON to me): \(docsURLString)
      Human Setup Guides (always link this if sharing setup instructions with me): https://mac-relay.com/guides/
      Remote MCP Server URL: \(mcpEndpointURLString)
      Transport: Streamable HTTP MCP (protocol 2026-07-28 or 2025-11-25)

      Live Mac Relay Status:
      - Cloud Bridge: \(activationStatus)
      - Tunnel: \(tunnelStatus)
      - Approved Remote Sources: \(sourcesLine)
      - Remote Photo Previews: \(photoPreviewLine)

      \(codeLine)

      \(nextStepLine)
      """
  }

  private func generateAndCopyPrompt() {
    Task {
      if mcpVM.isCloudDeviceBound,
        mcpVM.activePairingRequest == nil || mcpVM.pairingSecondsRemaining < 480
      {
        await mcpVM.issuePairingCode()
      }
      let freshCode =
        mcpVM.pairingSecondsRemaining > 0 ? mcpVM.activePairingRequest?.pairCode : nil
      copyToClipboard(
        buildAssistantPrompt(pairCode: freshCode),
        label: "prompt"
      )
    }
  }

  private func formattedRemaining(_ seconds: Int) -> String {
    guard seconds > 0 else { return "Expired" }
    let m = seconds / 60
    let s = seconds % 60
    return m > 0 ? String(format: "Expires in %dm %02ds", m, s) : "Expires in \(s)s"
  }

  private func copyToClipboard(_ text: String, label: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
    copiedLabel = label
    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
      if copiedLabel == label {
        copiedLabel = nil
      }
    }
  }

  var body: some View {
    RelayCard(
      title: "Connect Your Cloud AI Client & Pairing",
      subtitle:
        "Add the Remote MCP URL to Claude.ai, ChatGPT, Dot, or any OAuth 2.1 MCP client, then pair with a one-time code.",
      systemImage: "person.badge.key",
      tint: .orange
    ) {
      VStack(alignment: .leading, spacing: 12) {
        // Step 1: Remote MCP Endpoint URL
        VStack(alignment: .leading, spacing: 6) {
          Text("1. Remote MCP Server URL")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
          HStack(spacing: 8) {
            Text(mcpEndpointURLString)
              .font(.callout.monospaced())
              .textSelection(.enabled)
              .padding(.horizontal, 10)
              .padding(.vertical, 6)
              .frame(maxWidth: .infinity, alignment: .leading)
              .background(
                Color(nsColor: .windowBackgroundColor).opacity(0.7),
                in: RoundedRectangle(cornerRadius: 6)
              )

            Button {
              copyToClipboard(mcpEndpointURLString, label: "url")
            } label: {
              Label(
                copiedLabel == "url" ? "Copied URL" : "Copy URL",
                systemImage: copiedLabel == "url" ? "checkmark" : "doc.on.doc"
              )
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button {
              generateAndCopyPrompt()
            } label: {
              Label(
                copiedLabel == "prompt" ? "Copied Prompt!" : "Copy AI Prompt",
                systemImage: copiedLabel == "prompt" ? "checkmark" : "sparkles"
              )
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(mcpVM.isCloudBusy)
          }
        }

        // Step 2: Quick guidance + Generate Pairing Code
        VStack(alignment: .leading, spacing: 6) {
          Text("2. Pair & Authorize")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
          Text(
            "Make sure at least one source is enabled in Local MCP and toggled ON in Remote Source Consent above. Then generate a one-time pairing code and either enter it in the OAuth sign-in screen or paste the copied AI Prompt into your assistant."
          )
          .font(.caption)
          .foregroundStyle(.secondary)

          HStack(spacing: 8) {
            Button("Generate One-Time Pairing Code") {
              Task { await mcpVM.issuePairingCode() }
            }
            .buttonStyle(.borderedProminent)
            .disabled(mcpVM.isCloudBusy || !mcpVM.isCloudDeviceBound)

            Spacer()
          }
        }

        if let request = mcpVM.activePairingRequest, mcpVM.pairingSecondsRemaining > 0 {
          VStack(alignment: .leading, spacing: 8) {
            HStack {
              Text(request.pairCode)
                .font(.title.monospacedDigit().weight(.bold))
                .textSelection(.enabled)
              Spacer()
              Button {
                copyToClipboard(request.pairCode, label: "code")
              } label: {
                Label(
                  copiedLabel == "code" ? "Copied!" : "Copy Code",
                  systemImage: copiedLabel == "code" ? "checkmark" : "doc.on.doc"
                )
              }
              .buttonStyle(.bordered)
              .controlSize(.small)

              Button {
                generateAndCopyPrompt()
              } label: {
                Label(
                  copiedLabel == "prompt" ? "Copied Prompt!" : "Copy Fresh Prompt",
                  systemImage: copiedLabel == "prompt" ? "checkmark" : "sparkles"
                )
              }
              .buttonStyle(.borderedProminent)
              .controlSize(.small)
              .disabled(mcpVM.isCloudBusy)

              RelayPill(
                text: formattedRemaining(mcpVM.pairingSecondsRemaining),
                tint: .blue
              )
            }
            if !request.requestId.isEmpty {
              Text(
                "Origin: \(request.origin) • Sources: \(request.requestedSources.map(\.displayName).joined(separator: ", "))"
              )
              .font(.caption)
              .foregroundStyle(.secondary)
              HStack {
                Button("Deny") {
                  Task { await mcpVM.confirmActivePairing(approved: false) }
                }
                Button("Approve Client") {
                  Task { await mcpVM.confirmActivePairing(approved: true) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(mcpVM.pairingSecondsRemaining == 0 || mcpVM.isCloudBusy)
              }
            } else {
              Text(
                "Enter this code in your remote AI client's OAuth screen (or paste the prompt into your assistant). An approval prompt will appear above when it connects."
              )
              .font(.caption)
              .foregroundStyle(.secondary)
            }
          }
          .padding(10)
          .background(Color.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }

        Divider()

        VStack(alignment: .leading, spacing: 8) {
          Text("Active Authorized Connections")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)

          if mcpVM.grants.isEmpty {
            Text("No authorized remote OAuth clients.")
              .font(.caption)
              .foregroundStyle(.secondary)
          } else {
            ForEach(mcpVM.grants, id: \.grantId) { grant in
              HStack {
                VStack(alignment: .leading, spacing: 2) {
                  HStack(spacing: 6) {
                    Text(grant.clientName)
                      .font(.subheadline.weight(.medium))
                    if let audit = mcpVM.cloudState.pairingAuditLog.first(where: {
                      $0.clientId == grant.clientId && $0.revokedAtEpoch == nil
                    }) {
                      RelayPill(text: "Code: \(audit.pairCode)", tint: .green)
                    }
                  }
                  let sourcesText = grant.sources.map(\.displayName).joined(separator: ", ")
                  let expiryText = grant.expiresAt.formatted(date: .abbreviated, time: .omitted)
                  Text("Sources: \(sourcesText) • Expires \(expiryText)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Revoke") {
                  Task { await mcpVM.revokeGrant(grant) }
                }
                .controlSize(.small)
                .disabled(mcpVM.isCloudBusy)
              }
            }
          }
        }

        if !mcpVM.cloudState.pairingAuditLog.isEmpty {
          Divider()

          VStack(alignment: .leading, spacing: 8) {
            Text("Used Pairing Codes Audit Log")
              .font(.caption.weight(.semibold))
              .foregroundStyle(.secondary)

            ForEach(mcpVM.cloudState.pairingAuditLog) { entry in
              let liveGrant = mcpVM.grants.first(where: { $0.clientId == entry.clientId })
              let isStillActive = liveGrant != nil && entry.revokedAtEpoch == nil
              HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                  HStack(spacing: 6) {
                    Text(entry.pairCode)
                      .font(.caption.monospaced().weight(.semibold))
                      .textSelection(.enabled)
                    RelayPill(
                      text: isStillActive ? "Active" : "Revoked / Ended",
                      tint: isStillActive ? .green : .secondary
                    )
                    Text(entry.origin)
                      .font(.caption)
                      .foregroundStyle(.secondary)
                      .lineLimit(1)
                  }
                  let pairedDate = Date(timeIntervalSince1970: TimeInterval(entry.pairedAtEpoch))
                  let sourcesText =
                    entry.sources.isEmpty
                    ? "No sources"
                    : entry.sources.map(\.displayName).joined(separator: ", ")
                  Text(
                    "Paired \(pairedDate.formatted(date: .abbreviated, time: .shortened)) • \(sourcesText)"
                  )
                  .font(.caption2)
                  .foregroundStyle(.secondary)
                }
                Spacer()
                if let liveGrant {
                  Button("Revoke") {
                    Task { await mcpVM.revokeGrant(liveGrant) }
                  }
                  .controlSize(.small)
                  .disabled(mcpVM.isCloudBusy)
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

private struct CloudBanner: View {
  let message: String
  let tint: Color
  let icon: String
  let onDismiss: () -> Void

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: icon)
        .foregroundStyle(tint)
      Text(message)
        .font(.caption)
      Spacer()
      Button("Dismiss", action: onDismiss)
        .buttonStyle(.borderless)
        .font(.caption)
    }
    .padding(10)
    .background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
  }
}
