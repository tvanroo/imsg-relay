import AppKit
import RelayMCP
import RelayReadModel
import SwiftUI

struct CloudRemoteConsentCard: View {
  @ObservedObject var vm: RelayViewModel
  @ObservedObject var mcpVM: RelayMCPViewModel

  private var canTogglePhotoPreview: Bool {
    (mcpVM.policy.local.contains(.photos) && mcpVM.policy.remote.contains(.photos))
      || (mcpVM.policy.local.contains(.immich) && mcpVM.policy.remote.contains(.immich))
  }

  var body: some View {
    RelayCard(
      title: "Cloud permissions",
      subtitle:
        "Check what direct pairing shares before copying the prompt. Review each assistant in Connected assistants.",
      systemImage: "lock.shield",
      tint: .teal
    ) {
      VStack(alignment: .leading, spacing: 10) {
        Text(
          """
          Search only lets assistants find items by their visible details. Full content also lets them read \
          eligible text. Neither allows changes.

          Cloud Bridge processes results in memory. Your assistant receives approved results and may retain them. \
          Saved copies are separate.
          """
        )
        .font(.callout).foregroundStyle(.secondary)
        if mcpVM.isCloudDeviceBound && mcpVM.cloudAccessSync != .idle {
          CloudAccessNotice(mcpVM: mcpVM)
        }
        SourceAccessGroups(vm: vm, mcpVM: mcpVM, remote: true)
        if let error = mcpVM.mcpErrorMessage { Text(error).foregroundStyle(.orange) }
        Divider()
        VStack(alignment: .leading, spacing: 4) {
          Toggle(
            "Allow cloud photo previews",
            isOn: Binding(
              get: { mcpVM.policy.photoPreviewAllowed },
              set: { mcpVM.setPhotoPreviewAllowed($0) }
            )
          )
          .disabled(!canTogglePhotoPreview && !mcpVM.policy.photoPreviewAllowed)

          Text(
            "Requested previews include photo details and location if available. "
              + (canTogglePhotoPreview
                ? "Local assistants have separate preview settings."
                : "Enable Photos or Immich on this Mac and in Cloud Bridge first.")
          )
          .font(.caption2)
          .foregroundStyle(.secondary)
        }
      }
    }
  }
}

private struct CloudAccessNotice: View {
  @ObservedObject var mcpVM: RelayMCPViewModel

  var body: some View {
    let status = mcpVM.cloudAccessSync
    HStack(alignment: .center, spacing: 12) {
      if status.busy {
        ProgressView().controlSize(.small)
      } else {
        Image(systemName: "icloud.slash").foregroundStyle(.orange)
      }
      VStack(alignment: .leading, spacing: 3) {
        Text("Saved on this Mac").font(.headline)
        Text(status.explanation).fixedSize(horizontal: false, vertical: true)
        if !status.busy {
          Text("This Mac still blocks access you turned off.")
            .font(.callout).foregroundStyle(.secondary)
        }
      }
      .accessibilityElement(children: .combine)
      Spacer(minLength: 0)
      if !status.busy {
        Button(status.action) {
          if status == .account {
            mcpVM.openManageAccount()
          } else {
            Task { await mcpVM.syncRemotePolicyIfBound() }
          }
        }
        .disabled(mcpVM.isCloudBusy)
      }
    }
    .padding(12)
    .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
  }
}
