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
            mcpVM.openExternalURL(mcpVM.activeManageURL)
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
            mcpVM.openExternalURL(mcpVM.activeManageURL)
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
    mcpVM.policy.local.contains(.photos) && mcpVM.policy.remote.contains(.photos)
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
            "Allow Remote Photo Previews (EXIF-stripped JPEG)",
            isOn: Binding(
              get: { mcpVM.policy.photoPreviewAllowed },
              set: { mcpVM.setPhotoPreviewAllowed($0) }
            )
          )
          .disabled(!canTogglePhotoPreview && !mcpVM.policy.photoPreviewAllowed)

          Text(
            "Disclosure: Sends only explicitly requested still images re-encoded as "
              + "EXIF/GPS-stripped JPEGs (<= 500 KB). Requires Photos approved locally & remotely."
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

  var body: some View {
    RelayCard(
      title: "Remote Client Pairing & Authorized Grants",
      subtitle: "Generate a short-lived 6-digit pairing code to authorize a remote AI client.",
      systemImage: "person.badge.key",
      tint: .orange
    ) {
      VStack(alignment: .leading, spacing: 12) {
        HStack {
          Button("Generate 6-Digit Pairing Code") {
            Task { await mcpVM.issuePairingCode() }
          }
          .buttonStyle(.borderedProminent)
          .disabled(mcpVM.isCloudBusy || mcpVM.cloudState.deviceId == nil)

          Spacer()
        }

        if let request = mcpVM.activePairingRequest {
          VStack(alignment: .leading, spacing: 8) {
            HStack {
              Text(request.pairCode)
                .font(.title.monospacedDigit().weight(.bold))
              Spacer()
              RelayPill(
                text: mcpVM.pairingSecondsRemaining > 0
                  ? "Expires in \(mcpVM.pairingSecondsRemaining)s" : "Expired",
                tint: mcpVM.pairingSecondsRemaining > 0 ? .orange : .red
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
                "Enter this code in your remote AI client. An approval prompt will appear above when it connects."
              )
              .font(.caption)
              .foregroundStyle(.secondary)
            }
          }
          .padding(10)
          .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }

        if mcpVM.grants.isEmpty {
          Text("No authorized remote OAuth clients.")
            .font(.caption)
            .foregroundStyle(.secondary)
        } else {
          ForEach(mcpVM.grants, id: \.grantId) { grant in
            HStack {
              VStack(alignment: .leading, spacing: 2) {
                Text(grant.clientName)
                  .font(.subheadline.weight(.medium))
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
