import RelayMCP
import RelayReadModel
import SwiftUI

struct CloudEnvironmentCard: View {
  @ObservedObject var mcpVM: RelayMCPViewModel
  @State private var showAdvancedEndpoint: Bool = false
  @State private var customEndpointDraft: String = ""
  @State private var pendingEnvironmentSwitch: CloudBridgeEnvironment? = nil

  var body: some View {
    RelayCard(
      title: "Cloud Bridge Environment",
      subtitle:
        "Choose between the offline local sandbox or a live Mac Relay Cloud Bridge backend.",
      systemImage: "server.rack",
      tint: mcpVM.cloudBridgeEnvironment.badgeTint
    ) {
      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 10) {
          Picker(
            "Environment",
            selection: Binding(
              get: { mcpVM.cloudBridgeEnvironment },
              set: { next in
                guard next != mcpVM.cloudBridgeEnvironment else { return }
                if mcpVM.isCloudDeviceBound {
                  pendingEnvironmentSwitch = next
                } else {
                  Task { await mcpVM.selectEnvironment(next) }
                }
              }
            )
          ) {
            ForEach(CloudBridgeEnvironment.allCases) { env in
              Text(env.displayName).tag(env)
            }
          }
          .labelsHidden()
          .accessibilityLabel("Cloud Bridge environment")

          RelayPill(
            text: mcpVM.cloudBridgeEnvironment.endpointBadgeLabel,
            tint: mcpVM.cloudBridgeEnvironment.badgeTint
          )

          Spacer()

          RelayPill(
            text: "Tunnel: \(mcpVM.tunnelState.displayLabel)",
            tint: mcpVM.tunnelState.tintColor,
            systemImage: mcpVM.tunnelState.systemImage
          )
        }

        HStack(spacing: 8) {
          if mcpVM.isUsingMockCloudClient {
            Text("Target: In-memory mock Cloud Bridge (no network traffic)")
              .font(.caption)
              .foregroundStyle(.secondary)
          } else {
            let resolution = mcpVM.activeEndpointResolution
            Text("Endpoint: \(resolution.apiOrigin.absoluteString)")
              .font(.caption.monospaced())
              .foregroundStyle(.secondary)
            if resolution.isCustomOverride {
              RelayPill(text: "Custom Override", tint: .orange)
            }
          }
          Spacer()
        }

        if mcpVM.cloudBridgeEnvironment.isLive {
          DisclosureGroup("Advanced: Custom Endpoint Override", isExpanded: $showAdvancedEndpoint) {
            VStack(alignment: .leading, spacing: 8) {
              HStack(spacing: 8) {
                TextField(
                  "https://staging-api.mac-relay.com or http://127.0.0.1:8787",
                  text: $customEndpointDraft
                )
                .textFieldStyle(.roundedBorder)
                .font(.caption.monospaced())

                Button("Apply") {
                  Task { await mcpVM.applyCustomEndpointOverride(customEndpointDraft) }
                }
                .controlSize(.small)

                if !mcpVM.customEndpointURLInput.isEmpty {
                  Button("Reset") {
                    customEndpointDraft = ""
                    Task { await mcpVM.applyCustomEndpointOverride("") }
                  }
                  .controlSize(.small)
                }
              }
              Text("Leave blank to use the selected environment's default HTTPS endpoint.")
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            .padding(.top, 6)
          }
          .font(.caption)
        }
      }
    }
    .onAppear {
      customEndpointDraft = mcpVM.customEndpointURLInput
      if !mcpVM.customEndpointURLInput.isEmpty {
        showAdvancedEndpoint = true
      }
    }
    .onChange(of: mcpVM.customEndpointURLInput) { _, newValue in
      customEndpointDraft = newValue
    }
    .alert(
      "Switch Cloud Bridge Environment?",
      isPresented: Binding(
        get: { pendingEnvironmentSwitch != nil },
        set: { isPresented in
          if !isPresented { pendingEnvironmentSwitch = nil }
        }
      ),
      presenting: pendingEnvironmentSwitch
    ) { targetEnv in
      Button("Switch to \(targetEnv.shortLabel)", role: .destructive) {
        pendingEnvironmentSwitch = nil
        Task { await mcpVM.selectEnvironment(targetEnv) }
      }
      Button("Cancel", role: .cancel) {
        pendingEnvironmentSwitch = nil
      }
    } message: { _ in
      Text(
        "Switching environments stops the active tunnel and clears this Mac's local slot binding state for the current environment."
      )
    }
  }
}

struct CloudIncomingPairRequestCard: View {
  let review: PairingReview
  @ObservedObject var mcpVM: RelayMCPViewModel

  var showsActions = true
  private var request: CloudPairingRequest { review.request }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Label(
        request.grantId == nil ? "Confirm this Mac" : "Choose access for this assistant",
        systemImage: "person.badge.key.fill"
      )
      .font(.title3.bold()).foregroundStyle(Color.accentColor)
      Text(review.originCaption)
        .font(.callout).foregroundStyle(.secondary)
      PairingOrigin(address: request.origin)
      if let grantID = request.grantId {
        LabeledContent("Assistant name") {
          TextField("Required, e.g. Gemini Personal", text: $mcpVM.pairingNickname)
            .labelsHidden().textFieldStyle(.roundedBorder)
            .accessibilityLabel("Assistant name").disabled(mcpVM.isCloudBusy)
        }
        Text(
          mcpVM.validatedPairingNickname == nil && !mcpVM.pairingNickname.isEmpty
            ? "Enter a name on one line, up to 32 characters."
            : "Choose a name you recognize. Flows and assistant messages use it too."
        ).font(.caption).foregroundStyle(.secondary)
        Text("Connection ID · \(grantID.suffix(8))")
          .font(.caption.monospaced()).foregroundStyle(.secondary)
      }
      if mcpVM.incomingPairSecondsRemaining > 0 {
        Text(
          request.grantId == nil
            ? "Check that the address matches your browser. Confirm here, then finish in your browser."
            : "Match the address in your browser. Approve access here once and choose Connect in the browser."
        )
        .fixedSize(horizontal: false, vertical: true)
        if request.grantId != nil {
          PairingAccessPicker(request: request, model: mcpVM)
        } else {
          if !request.requestedSources.isEmpty {
            Text(
              "Requested: \(request.requestedSources.map(\.displayName).sorted().joined(separator: ", "))"
            )
            .fixedSize(horizontal: false, vertical: true)
          }
          if request.requestsAssistantSend || request.requestsAssistantReceive {
            if request.requestsAssistantSend {
              Label("Send to assistants", systemImage: "paperplane")
            }
            if request.requestsAssistantReceive {
              Label("Receive from assistants", systemImage: "tray")
            }
            Text("Messages can only travel along directions you enable in Flows.")
              .font(.callout).foregroundStyle(.secondary)
          }
          if request.requestsPhotoPreview {
            Label(
              "If you allow photo previews, they may include location data.",
              systemImage: "location"
            )
            .fixedSize(horizontal: false, vertical: true)
          }
        }
        Text("Didn’t start this request? Choose Deny.")
          .font(.callout)
        Text("Expires in \(mcpVM.incomingPairSecondsRemaining)s")
          .font(.callout.monospacedDigit())
        if mcpVM.pairingNeedsRetry {
          Text("Couldn’t reach Cloud Bridge. Check your connection and try again.")
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(.orange)
        }
      } else {
        Text("This request expired. Start again in your browser to connect.")
          .fixedSize(horizontal: false, vertical: true)
      }
      if showsActions { PairingDecisionActions(review: review, mcpVM: mcpVM) }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(14)
    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
  }
}

struct PairingDecisionActions: View {
  let review: PairingReview
  @ObservedObject var mcpVM: RelayMCPViewModel

  var body: some View {
    if mcpVM.incomingPairSecondsRemaining > 0 {
      HStack(spacing: 12) {
        Button("Deny") {
          Task { await mcpVM.confirmIncomingPairing(review, approved: false) }
        }
        Button(review.request.grantId == nil ? "Confirm Mac" : "Approve access") {
          Task { await mcpVM.confirmIncomingPairing(review, approved: true) }
        }
        .disabled(
          review.request.grantId != nil
            && (mcpVM.validatedPairingNickname == nil
              || mcpVM.pairingSelection.decision(
                for: review.request, policy: mcpVM.policy)?.canApprove != true)
        )
        .buttonStyle(.borderedProminent)
      }
      .disabled(mcpVM.isCloudBusy)
    } else {
      Button("Dismiss") { mcpVM.dismissIncomingPairRequest(review) }
    }
  }
}

// SwiftUI can add visual hyphens mid-hostname. Wrap the exact selectable address instead.
private struct PairingOrigin: NSViewRepresentable {
  let address: String

  func makeNSView(context: Context) -> NSTextField {
    let field = NSTextField(wrappingLabelWithString: address)
    field.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .medium)
    field.isSelectable = true
    field.lineBreakMode = .byCharWrapping
    field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return field
  }

  func updateNSView(_ field: NSTextField, context: Context) {
    if field.stringValue != address { field.stringValue = address }
  }

  func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextField, context: Context) -> CGSize?
  {
    guard let width = proposal.width, width > 0, width.isFinite, let cell = nsView.cell else {
      return nil
    }
    let bounds = CGRect(x: 0, y: 0, width: width, height: CGFloat.greatestFiniteMagnitude)
    return CGSize(width: width, height: ceil(cell.cellSize(forBounds: bounds).height))
  }
}

struct CloudKeepAwakeCard: View {
  @ObservedObject var mcpVM: RelayMCPViewModel

  var body: some View {
    RelayCard(
      title: "Keep Awake on AC Power",
      subtitle:
        "Defaults OFF. Holds an idle-sleep assertion only on AC power when entitled, connected, healthy, and awake.",
      systemImage: "bolt.shield",
      tint: .green
    ) {
      VStack(alignment: .leading, spacing: 10) {
        Toggle(
          "Keep Mac awake while on AC power",
          isOn: Binding(
            get: { mcpVM.cloudState.keepAwakeOnAC },
            set: { mcpVM.setKeepAwakeOnAC($0) }
          )
        )

        HStack(spacing: 8) {
          RelayPill(
            text: "Tunnel: \(mcpVM.tunnelState.displayLabel)",
            tint: mcpVM.tunnelState.tintColor,
            systemImage: mcpVM.tunnelState.systemImage
          )
          RelayPill(
            text: mcpVM.keepAwakeState.onACPower ? "AC Power" : "On Battery",
            tint: mcpVM.keepAwakeState.onACPower ? .green : .orange
          )
          RelayPill(
            text: mcpVM.keepAwakeState.isAssertionActive
              ? "Assertion Active" : "Assertion Inactive",
            tint: mcpVM.keepAwakeState.isAssertionActive ? .green : .gray
          )
          RelayPill(
            text: mcpVM.keepAwakeState.permissionsHealthy
              ? "Permissions Healthy" : "Permissions Incomplete",
            tint: mcpVM.keepAwakeState.permissionsHealthy ? .green : .secondary
          )
        }

        if let err = mcpVM.keepAwakeState.lastErrorDescription {
          Text(err)
            .font(.caption2)
            .foregroundStyle(.red)
        }
      }
    }
  }
}
