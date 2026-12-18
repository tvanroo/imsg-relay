import AppKit
import RelayMCP
import RelayReadModel
import SwiftUI

enum CloudBridgePricing {
  static let annualRate = "$10 USD/year"
  static let buyTitle = "Buy License (\(annualRate))"

  // A signed plan identifies the billing interval, not the subscriber's renewal price.
  static func planLabel(_ plan: CloudPlan, isTrial: Bool) -> String {
    if isTrial { return "Free test drive" }
    switch plan {
    case .standardMonthly: return "Monthly"
    case .standardYearly: return "Yearly"
    default: return plan.rawValue
    }
  }
}

private struct CloudPurchaseActions<Actions: View>: View {
  @ViewBuilder let actions: Actions

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 8) { actions }.fixedSize()
      VStack(alignment: .leading, spacing: 8) { actions }.fixedSize()
    }
  }
}

struct CloudBridgeView: View {
  @ObservedObject var vm: RelayViewModel
  @ObservedObject var mcpVM: RelayMCPViewModel
  @State private var showEnvironmentCard: Bool = false

  var body: some View {
    RelayPageContainer {
      RelayPageHeader(
        title: "Cloud Bridge",
        subtitle: "Choose what your AI assistants can read from this Mac over the internet."
      ) {
        CloudPurchaseActions {
          if !mcpVM.isCloudDeviceBound {
            Button(CloudBridgePricing.buyTitle) {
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

      if let step = mcpVM.browserStep {
        BrowserPairingNotice(step: step)
      } else if let status = mcpVM.cloudStatusMessage {
        CloudBanner(message: status, tint: .green, icon: "checkmark.circle.fill") {
          mcpVM.cloudStatusMessage = nil
        }
      }

      if let issue = mcpVM.partialPairingMessage, mcpVM.browserStep?.partialMessage == nil {
        CloudBanner(message: issue, tint: .orange, icon: "exclamationmark.triangle.fill") {
          mcpVM.partialPairing = nil
        }
      }

      if let error = mcpVM.cloudErrorMessage {
        CloudBanner(message: error, tint: .red, icon: "exclamationmark.triangle.fill") {
          mcpVM.cloudErrorMessage = nil
        }
      }

      if let review = mcpVM.incomingReview {
        CloudIncomingPairRequestCard(review: review, mcpVM: mcpVM)
          .id(review.id)
      }

      CloudPairingAndGrantsCard(mcpVM: mcpVM)

      if mcpVM.trialShutdownRequired {
        RelayCard(
          title: "Ending test drive",
          subtitle: mcpVM.trialEndIssue ?? "Stopping remote access on this Mac…",
          systemImage: "timer", tint: .orange
        ) {
          if !mcpVM.isEndingTrial {
            Button("Try again") {
              Task { await mcpVM.endCloudTrial(expired: !mcpVM.isCloudTrialActive) }
            }
          }
        }
      } else {
        if let trialExpiresAt = mcpVM.activeTrialExpiresAt, mcpVM.isCloudTrialActive {
          CloudTrialActiveBanner(expiresAt: trialExpiresAt, mcpVM: mcpVM)
        }

        if !mcpVM.isCloudDeviceBound {
          CloudGetStartedCard(mcpVM: mcpVM)
        }

        CloudActivationCard(mcpVM: mcpVM)
        CloudStatusAndSlotsCard(mcpVM: mcpVM)
        ConnectedAssistants(mcpVM: mcpVM)
        CloudRemoteConsentCard(vm: vm, mcpVM: mcpVM)
      }
      CloudKeepAwakeCard(mcpVM: mcpVM)

      DisclosureGroup(
        "Advanced: Cloud Bridge Environment & Endpoint", isExpanded: $showEnvironmentCard
      ) {
        CloudEnvironmentCard(mcpVM: mcpVM)
          .padding(.top, 8)
      }
      .font(.caption.weight(.medium))
      .foregroundStyle(.secondary)
      .padding(.horizontal, 4)
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
    { _ in
      Task { await mcpVM.refreshAfterBrowserConsent() }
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

struct CloudGetStartedCard: View {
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
          """
          Connect up to 3 Macs. Choose what each assistant can read and revoke access anytime. \
          Your subscription renews yearly until you cancel.
          """
        )
        .font(.subheadline)
        .foregroundStyle(.secondary)

        CloudPurchaseActions {
          Button {
            mcpVM.openExternalURL(mcpVM.activePricingURL)
          } label: {
            Label(CloudBridgePricing.buyTitle, systemImage: "cart.fill")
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
        }

        Text(
          """
          No signup required. Starting a test drive lets us count first and repeat starts using a monthly ID. \
          Temporary access ends after 90 minutes.
          """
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

  private var summary: some View {
    HStack(alignment: .top, spacing: 10) {
      RelayIconBadge(systemImage: "timer", tint: .orange, size: 30)
      VStack(alignment: .leading, spacing: 4) {
        Text("90-minute free test drive").font(.headline)
        Text("Ends in \(expiresAt, style: .relative)")
          .font(.subheadline.weight(.medium))
          .monospacedDigit()
        Text("Remote access ends with the test drive. Local permissions stay the same.")
          .font(.callout)
          .foregroundStyle(.secondary)
      }
      .fixedSize(horizontal: false, vertical: true)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  @ViewBuilder private var actions: some View {
    Button(CloudBridgePricing.buyTitle) {
      mcpVM.openExternalURL(mcpVM.activePricingURL)
    }
    .buttonStyle(.borderedProminent)
    Button("End Test Drive") {
      Task { await mcpVM.endCloudTrial(expired: false) }
    }
    .disabled(mcpVM.isCloudBusy || mcpVM.isEndingTrial)
    .buttonStyle(.bordered)
  }

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 12) {
        summary.frame(minWidth: 320)
        HStack(spacing: 8) { actions }.fixedSize()
      }
      VStack(alignment: .leading, spacing: 12) {
        summary
        ViewThatFits(in: .horizontal) {
          HStack(spacing: 8) { actions }.fixedSize()
          VStack(alignment: .leading, spacing: 8) { actions }
        }
      }
    }
    .controlSize(.small)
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

struct CloudActivationCard: View {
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
            RelayPill(
              text: CloudBridgePricing.planLabel(plan, isTrial: mcpVM.isCloudTrialActive),
              tint: .blue)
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
          if !mcpVM.isCloudTrialActive, let periodEnd = mcpVM.remoteStatus?.periodEnd {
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

private struct CloudBanner: View {
  let message: String
  let tint: Color
  let icon: String
  let onDismiss: () -> Void

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: icon).foregroundStyle(tint)
      Text(message).font(.caption)
      Spacer()
      Button("Dismiss", action: onDismiss).buttonStyle(.borderless).font(.caption)
    }
    .padding(10)
    .background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
  }
}
