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
  let request: CloudPairingRequest
  @ObservedObject var mcpVM: RelayMCPViewModel

  private var requestedSourcesLabel: String {
    let names = request.requestedSources.map(\.displayName).sorted()
    return names.isEmpty ? "None specified" : names.joined(separator: ", ")
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 8) {
        Label("Inbound Remote Client Pairing Request", systemImage: "bell.badge.fill")
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.orange)
        Spacer()
        RelayPill(
          text: mcpVM.incomingPairSecondsRemaining > 0
            ? "Expires in \(mcpVM.incomingPairSecondsRemaining)s" : "Expired",
          tint: mcpVM.incomingPairSecondsRemaining > 0 ? .orange : .red
        )
      }

      VStack(alignment: .leading, spacing: 4) {
        Text("Origin: \(request.origin)")
          .font(.caption.weight(.medium))
        Text("Client ID: \(request.clientId)")
          .font(.caption2.monospaced())
          .foregroundStyle(.secondary)
        Text("Requested Sources: \(requestedSourcesLabel)")
          .font(.caption)
          .foregroundStyle(.secondary)
        if !request.pairCode.isEmpty {
          Text("Pairing Code: \(request.pairCode)")
            .font(.caption.monospaced())
            .foregroundStyle(.secondary)
        }
      }

      Text(
        """
        Approve only a client you recognize. Approved results reach the assistant. Review expanded sources \
        separately in Connected assistants after pairing.
        """
      )
      .font(.callout)
      if request.requestsPhotoPreview {
        RelayPill(
          text: "Requests photo previews, which may include location metadata",
          tint: .orange,
          systemImage: "photo.badge.exclamationmark"
        )
      }

      HStack(spacing: 8) {
        Button("Deny") {
          Task { await mcpVM.confirmIncomingPairing(approved: false) }
        }
        .disabled(mcpVM.isCloudBusy)

        Button("Approve Client") {
          Task { await mcpVM.confirmIncomingPairing(approved: true) }
        }
        .buttonStyle(.borderedProminent)
        .disabled(mcpVM.incomingPairSecondsRemaining == 0 || mcpVM.isCloudBusy)

        Spacer()

        if mcpVM.incomingPairSecondsRemaining == 0 {
          Button("Dismiss") {
            mcpVM.dismissIncomingPairRequest()
          }
          .controlSize(.small)
        }
      }
    }
    .padding(12)
    .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
    .overlay(
      RoundedRectangle(cornerRadius: 10)
        .stroke(Color.orange.opacity(0.35), lineWidth: 1)
    )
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
