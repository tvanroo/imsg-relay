import RelayMCP
import RelayReadModel
import SwiftUI

struct OnboardingWizardView: View {
  @ObservedObject var vm: RelayViewModel
  @ObservedObject var mcpVM: RelayMCPViewModel
  @State private var stepIndex: Int = 0

  private let stepTitles = [
    "1. Stays on Your Mac",
    "2. Permissions & Safety",
    "3. Free Relays & Local MCP",
    "4. Optional Cloud Bridge",
  ]

  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      HStack(alignment: .center) {
        VStack(alignment: .leading, spacing: 4) {
          Text("Welcome to Mac Relay")
            .font(.title2.weight(.semibold))
          Text(stepTitles[stepIndex])
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        Spacer()
        RelayPill(text: "Step \(stepIndex + 1) of 4", tint: .accentColor)
      }

      Divider()

      ScrollView {
        Group {
          switch stepIndex {
          case 0:
            OnboardingStepOneView()
          case 1:
            OnboardingStepTwoView(vm: vm, mcpVM: mcpVM)
          case 2:
            OnboardingStepThreeView(mcpVM: mcpVM)
          default:
            OnboardingStepFourView(mcpVM: mcpVM)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }

      Divider()

      HStack {
        Button("Skip Setup") {
          mcpVM.skipOnboarding()
        }
        .accessibilityLabel("Skip Setup and close onboarding wizard")

        Spacer()

        if stepIndex > 0 {
          Button("Back") {
            stepIndex -= 1
          }
        }

        if stepIndex < stepTitles.count - 1 {
          Button("Continue") {
            stepIndex += 1
          }
          .buttonStyle(.borderedProminent)
        } else {
          Button("Finish") {
            mcpVM.completeOnboarding()
          }
          .buttonStyle(.borderedProminent)
        }
      }
    }
    .padding(24)
    .frame(width: 640, height: 500)
    .task {
      await mcpVM.refreshAll(from: vm)
    }
  }
}

private struct OnboardingStepOneView: View {
  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      RelayCard(
        title: "Private by Default",
        subtitle: "Your messages, photos, notes, voice memos, and contacts stay on your Mac.",
        systemImage: "lock.desktopcomputer",
        tint: .teal
      ) {
        VStack(alignment: .leading, spacing: 8) {
          Label(
            "All 5 MCP data sources default to OFF until you turn them on.",
            systemImage: "hand.raised")
          Label(
            "Free local relays (Messages -> Gmail, Photos -> NAS/S3) and Local MCP work without a Cloud account.",
            systemImage: "checkmark.circle")
          Label(
            "You can inspect configuration diffs and undo every AI client install.",
            systemImage: "arrow.uturn.backward.circle")
        }
        .font(.callout)
      }
    }
  }
}

private struct OnboardingStepTwoView: View {
  @ObservedObject var vm: RelayViewModel
  @ObservedObject var mcpVM: RelayMCPViewModel

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(
        "Grant only the macOS permissions needed for the sources you plan to use. You can skip and grant them later."
      )
      .font(.callout)
      .foregroundStyle(.secondary)

      PermissionRow(
        title: "Full Disk Access (Messages, Notes, Voice Memos)",
        granted: mcpVM.fullDiskAccessGranted,
        primaryLabel: "Open Settings"
      ) {
        vm.openFullDiskAccessSettings()
      }

      PermissionRow(
        title: "Contacts Access",
        granted: mcpVM.contactsAuthorized,
        primaryLabel: "Grant Contacts"
      ) {
        vm.requestContactsPermission()
      }

      PermissionRow(
        title: "Photos Library Access",
        granted: mcpVM.photosAuthorization.canReadAssets,
        primaryLabel: "Grant Photos"
      ) {
        vm.requestPhotosPermission()
      }

      HStack {
        Button("Re-check Permissions") {
          Task {
            await vm.refreshStatus()
            await mcpVM.refreshTCCStatuses(from: vm)
          }
        }
        Spacer()
      }
    }
  }
}

private struct PermissionRow: View {
  let title: String
  let granted: Bool
  let primaryLabel: String
  let action: () -> Void

  var body: some View {
    HStack {
      VStack(alignment: .leading, spacing: 2) {
        Text(title)
          .font(.subheadline.weight(.medium))
        RelayPill(text: granted ? "Granted" : "Needs Access", tint: granted ? .green : .orange)
      }
      Spacer()
      if !granted {
        Button(primaryLabel, action: action)
          .controlSize(.small)
      }
    }
    .padding(10)
    .background(
      Color(nsColor: .controlBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
  }
}

private struct OnboardingStepThreeView: View {
  @ObservedObject var mcpVM: RelayMCPViewModel

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      RelayCard(
        title: "Local MCP Sources (All Default OFF)",
        subtitle: "Opt in to any read-only sources you want local AI clients to access.",
        systemImage: "checklist",
        tint: .blue
      ) {
        VStack(alignment: .leading, spacing: 8) {
          ForEach(MCPSource.allCases, id: \.self) { source in
            Toggle(
              source.displayName,
              isOn: Binding(
                get: { mcpVM.policy.local.contains(source) },
                set: { mcpVM.setLocalSource(source, enabled: $0) }
              )
            )
          }
        }
      }

      RelayCard(
        title: "Detected Local AI Clients",
        subtitle:
          "Install Mac Relay into any detected client now, or configure later in Local MCP.",
        systemImage: "server.rack",
        tint: .indigo
      ) {
        let detected = mcpVM.harnessDetections.filter { $0.status != .notInstalled }
        if detected.isEmpty {
          Text(
            "No local AI client configs detected yet. You can install any of the 9 supported clients anytime from Local MCP."
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        } else {
          VStack(alignment: .leading, spacing: 8) {
            ForEach(detected, id: \.harness) { item in
              HStack {
                Text(item.harness.displayName)
                  .font(.subheadline)
                Spacer()
                if item.status == .configured {
                  RelayPill(text: "Configured", tint: .green)
                } else {
                  Button("Install") {
                    Task { await mcpVM.installHarness(item.harness) }
                  }
                  .controlSize(.small)
                }
              }
            }
          }
        }
      }
    }
  }
}

private struct OnboardingStepFourView: View {
  @ObservedObject var mcpVM: RelayMCPViewModel

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      RelayCard(
        title: "Optional Cloud Bridge",
        subtitle:
          "Access approved sources from Claude.ai, ChatGPT, or mobile clients using an encrypted tunnel.",
        systemImage: "lock.icloud",
        tint: .purple
      ) {
        VStack(alignment: .leading, spacing: 10) {
          Text(
            "Cloud Bridge is completely optional. Skip or finish now to use free local relays "
              + "and Local MCP, or enter a MRLY- license code below."
          )
          .font(.callout)
          .foregroundStyle(.secondary)

          HStack {
            TextField("MRLY-XXXX-XXXX-XXXX-XXXX", text: $mcpVM.licenseCodeInput)
              .textFieldStyle(.roundedBorder)
              .font(.body.monospaced())
            Button("Activate") {
              Task { await mcpVM.activateWithLicenseCode() }
            }
            .disabled(
              mcpVM.isCloudBusy
                || mcpVM.licenseCodeInput.trimmingCharacters(in: .whitespaces).isEmpty)
          }

          if let status = mcpVM.cloudStatusMessage {
            Text(status)
              .font(.caption)
              .foregroundStyle(.green)
          }
          if let error = mcpVM.cloudErrorMessage {
            Text(error)
              .font(.caption)
              .foregroundStyle(.red)
          }

          HStack(spacing: 12) {
            Button("View Pricing") {
              mcpVM.openExternalURL(RelayMCPViewModel.pricingURL)
            }
            .buttonStyle(.link)
            .font(.caption)

            Button("Manage Account") {
              mcpVM.openExternalURL(RelayMCPViewModel.manageURL)
            }
            .buttonStyle(.link)
            .font(.caption)
          }
        }
      }
    }
  }
}
