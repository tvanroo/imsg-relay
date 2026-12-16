import AppKit
import RelayMCP
import RelayReadModel
import SwiftUI

struct CloudPairingAndGrantsCard: View {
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
    let base =
      mcpEndpointURLString.hasSuffix("/mcp")
      ? String(mcpEndpointURLString.dropLast(4))
      : mcpEndpointURLString
    return "\(base)/docs?v=\(appMarketingVersion)"
  }

  private func buildAssistantPrompt() -> String {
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

    let codeLine =
      "Use OAuth 2.1 + PKCE when supported. Have me enter the one-time code in the authorization screen, or use the client’s secure bearer-token setting for direct pairing. Never ask for a code in chat."
    let nextStepLine =
      (mcpVM.isCloudDeviceBound && mcpVM.tunnelState == .connected && !remoteSourcesList.isEmpty)
      ? "Once connected, call `sources_list` first to confirm access, then report only available sources. If a permission is missing, guide me to Connected assistants to review the request."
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
      - Remote limits (individual approvals still required): \(sourcesLine)
      - Remote Photo Previews: \(photoPreviewLine)

      \(codeLine)

      \(nextStepLine)
      """
  }

  private func generateAndCopyPrompt() {
    copyToClipboard(buildAssistantPrompt(), label: "prompt")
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
            "Choose a remote limit, then generate a one-time code. Enter it on the OAuth screen or in a trusted client’s secure bearer-token setting. Keep codes out of chat. The copied prompt contains setup instructions only."
          )
          .font(.caption)
          .foregroundStyle(.secondary)

          HStack(spacing: 8) {
            Button("Generate One-Time Pairing Code") {
              Task { await mcpVM.issuePairingCode() }
            }
            .buttonStyle(.borderedProminent)
            .disabled(mcpVM.isCloudBusy || !mcpVM.isCloudDeviceBound || mcpVM.policy.remote.isEmpty)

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
                "After pairing, refresh Connected assistants and review the exact connection. Expanded sources stay off until you choose what to share."
              )
              .font(.caption)
              .foregroundStyle(.secondary)
            }
          }
          .padding(10)
          .background(Color.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }

        Divider()

        if !mcpVM.cloudState.pairingAuditLog.isEmpty {
          Divider()

          DisclosureGroup("Connection history") {

            ForEach(mcpVM.cloudState.pairingAuditLog) { entry in
              let liveGrant = mcpVM.grants.first(where: { $0.grantId == entry.id })
              let isStillActive = liveGrant != nil && entry.revokedAtEpoch == nil
              HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                  HStack(spacing: 6) {
                    Text("…\(entry.id.suffix(8))")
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
