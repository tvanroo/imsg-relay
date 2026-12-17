import RelayMCP
import RelayReadModel
import SwiftUI

struct OnboardingWizardView: View {
  @ObservedObject var vm: RelayViewModel
  @ObservedObject var mcpVM: RelayMCPViewModel
  @State private var stepIndex: Int = 0

  private let stepTitles = [
    "1. Choose what to share",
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
            OnboardingStepThreeView(vm: vm, mcpVM: mcpVM)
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
        subtitle: "Keep your sources on this Mac and decide which assistants can request results.",
        systemImage: "lock.desktopcomputer",
        tint: .teal
      ) {
        VStack(alignment: .leading, spacing: 8) {
          Label(
            "Each source starts off. Setup checks leave assistant access unchanged.",
            systemImage: "hand.raised")
          Label(
            "Local MCP and saved copies are free. Copies sent to Gmail or storage stay there even after you revoke assistant access.",
            systemImage: "checkmark.circle")
          Label(
            "Approved results go to your assistant. Paid Cloud Bridge processes remote results in memory without storing their content.",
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

      SourceAccessGroups(vm: vm, mcpVM: mcpVM, checksOnly: true)
    }
  }
}

private struct OnboardingStepThreeView: View {
  @ObservedObject var vm: RelayViewModel
  @ObservedObject var mcpVM: RelayMCPViewModel

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      LocalMCPSourcesCard(vm: vm, mcpVM: mcpVM)
      if let error = mcpVM.mcpErrorMessage { Text(error).foregroundStyle(.orange) }
      RelayCard(
        title: "Local assistants",
        subtitle:
          "Choose what each assistant can read. Saved copies are separate.",
        systemImage: "server.rack",
        tint: .indigo
      ) {
        let detected = mcpVM.harnessDetections.filter { $0.status != .notInstalled }
        if detected.isEmpty {
          Text(
            "No local clients detected. You can configure them later in Local MCP."
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        } else {
          VStack(alignment: .leading, spacing: 8) {
            ForEach(detected, id: \.harness) { item in
              VStack(alignment: .leading, spacing: 6) {
                HStack {
                  Text(item.harness.displayName).font(.subheadline.weight(.semibold))
                  Spacer()
                  switch item.status {
                  case .configured:
                    if mcpVM.effectiveLocalSources(for: item.harness).isEmpty {
                      RelayPill(text: "Access off", tint: .secondary)
                    } else {
                      RelayPill(text: "Read only", tint: .green)
                    }
                  case .availableNotConfigured:
                    Button("Install") {
                      Task { await mcpVM.installHarness(item.harness) }
                    }
                    .disabled(mcpVM.harnessBusyID != nil)
                    .controlSize(.small)
                    .accessibilityLabel("Install Mac Relay for \(item.harness.displayName)")
                  case .notInstalled, .conflict, .unsupportedRemote, .error:
                    Text("Review in Connections → Local access").foregroundStyle(.secondary)
                  }
                }
                if item.status == .configured {
                  LocalAssistantAccess(detection: item, mcpVM: mcpVM, showLegacyMenu: false)
                  if let note = mcpVM.connectionNote(for: item.harness) {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                  }
                }
              }
              .padding(.vertical, 4)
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
          "Review what direct pairing shares in Cloud Bridge before connecting. You can limit each assistant separately.",
        systemImage: "lock.icloud",
        tint: .purple
      ) {
        VStack(alignment: .leading, spacing: 10) {
          Text(
            "Local relays and Local MCP are free. Cloud Bridge costs \(CloudBridgePricing.annualRate) "
              + "for up to 3 Macs. If you already have a license, enter your code below."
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
              mcpVM.openExternalURL(mcpVM.activePricingURL)
            }
            .buttonStyle(.link)
            .font(.caption)

            Button("Manage Account") {
              mcpVM.openExternalURL(mcpVM.activeManageURL)
            }
            .buttonStyle(.link)
            .font(.caption)
          }
        }
      }
    }
  }
}
