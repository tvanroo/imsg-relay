import RelayCore
import SwiftUI

struct ArchiveFlowEditor: View {
  @ObservedObject var vm: RelayViewModel
  @Environment(\.dismiss) private var dismiss
  @State private var draft: MultiRelayConfig
  @State private var selectedEndpoint: CopyEndpoint?

  init(vm: RelayViewModel) {
    self.vm = vm
    _draft = State(initialValue: vm.multiConfig)
  }

  var body: some View {
    RelayPageContainer {
      RelayPageHeader(
        title: "Archive flows",
        subtitle:
          "Choose where each source goes. Turning a flow off leaves existing copies in place."
      ) {
        Button("Save flows") {
          if vm.saveArchiveRoutes(draft) { dismiss() }
        }
        .buttonStyle(.borderedProminent)
        .disabled(vm.isRunningPhotosTask || vm.isRunningAdditionalSources || !valid)
      }
      if vm.isRunningPhotosTask || vm.isRunningAdditionalSources {
        Text("Wait for the current transfer to finish before saving.")
      }
      ForEach(ArchiveSource.allCases, id: \.self) { source in
        RelayCard {
          HStack {
            Text(source.rawValue).font(.headline)
            Spacer()
            Button("Configure routes…") { selectedEndpoint = source.endpoint }
              .disabled(draft != vm.multiConfig)
            Toggle(
              "Enabled",
              isOn: Binding(
                get: { draft.isEnabled(source) },
                set: { draft.setArchiveEnabled($0, for: source) })
            )
            .toggleStyle(.switch)
            .disabled(draft.primaryID(for: source) == nil)
          }
          Picker(
            source == .photos ? "Primary" : "Save to",
            selection: Binding(
              get: { draft.primaryID(for: source) ?? "" },
              set: { draft.selectPrimary($0.isEmpty ? nil : $0, for: source) }
            )
          ) {
            Text("None").tag("")
            ForEach(draft.destinations.filter { source.accepts($0.kind) }) { dest in
              Text(draft.storageLabel(dest) + (dest.enabled ? "" : " (off)")).tag(dest.id)
            }
          }
          if draft.isEnabled(source) && draft.activePrimary(for: source) == nil {
            Text(
              "The primary route is blocked. Configure routes to see restrictions and available copies."
            )
            .foregroundStyle(.orange)
          }
          if source == .photos {
            PhotosBackupStatus(
              vm: vm,
              hasUnsavedChanges: draft.photos != vm.multiConfig.photos
                || draft.destinations != vm.multiConfig.destinations)
          }
          let others = draft.destinations.filter {
            $0.id != draft.primaryID(for: source) && source.accepts($0.kind)
          }
          if !others.isEmpty && draft.primaryID(for: source) != nil {
            DisclosureGroup("Additional copies (\(draft.secondaryIDs(for: source).count))") {
              LazyVStack(alignment: .leading) {
                ForEach(others) { destination in
                  Toggle(
                    draft.storageLabel(destination) + (destination.enabled ? "" : " (off)"),
                    isOn: Binding(
                      get: { draft.routes(source, to: destination.id) },
                      set: { draft.setRoute($0, from: source, to: destination.id) }))
                }
              }
            }
          }
        }
      }
      Text(
        "Immich accepts photos and videos. Choose file storage for Notes, Voice Memos and Contacts. Run these backups from Mac backups."
      )
      .foregroundStyle(.secondary)
      Button("Cancel") { dismiss() }
    }
    .sheet(item: $selectedEndpoint, onDismiss: refreshDraft) { endpoint in
      CopyRouteEditor(vm: vm, endpoint: endpoint, open: nil)
    }
  }

  private func refreshDraft() { draft = vm.multiConfig }

  private var valid: Bool {
    ArchiveSource.allCases.allSatisfy {
      !draft.isEnabled($0) || draft.primaryID(for: $0) != nil
    }
  }
}

/// The draft only edits routing. Backup actions always use the saved configuration.
struct PhotosBackupStatus: View {
  @ObservedObject var vm: RelayViewModel
  var hasUnsavedChanges = false
  var showCounts = true

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      if hasUnsavedChanges {
        Text("Save your changes or cancel before managing the photo backup.")
          .foregroundStyle(.secondary)
      } else if vm.isRunningPhotosBackup {
        HStack {
          ProgressView().controlSize(.small)
          Text(vm.photosBackupPaused ? "Pausing backup…" : "Backing up photos…")
          Spacer()
          Button("Pause backup") { vm.pausePhotosPipeline() }
            .disabled(vm.photosBackupPaused)
        }
      } else if vm.multiConfig.photos.enabled
        && !vm.multiConfig.activeDestinations(for: .photos).isEmpty
      {
        if !vm.photosAuthorization.canReadAssets {
          Text("Allow Mac Relay to read Apple Photos to continue the backup.")
          Button("Grant Photos Access") { vm.requestPhotosPermission() }
          Button("Open Photos Settings") { vm.openPhotosSettings() }
        } else if vm.photosBackupPaused || vm.photosBackupFailure != nil {
          Label(
            vm.photosBackupPaused ? "Backup paused" : "Backup couldn’t finish",
            systemImage: vm.photosBackupPaused
              ? "pause.circle.fill" : "exclamationmark.triangle.fill"
          )
          .font(.headline).foregroundStyle(.orange)
          Text(vm.photosBackupPaused ? vm.photosPauseReason : vm.photosTaskMessage)
            .fixedSize(horizontal: false, vertical: true)
          if let failure = vm.photosBackupFailure {
            DisclosureGroup("Technical details") {
              Text(failure).font(.caption).textSelection(.enabled)
            }
          }
          Button(vm.photosBackupPaused ? "Resume backup" : "Retry backup") {
            vm.resumePhotosPipeline()
          }
          .buttonStyle(.borderedProminent)
          .disabled(vm.isRunningPhotosTask)
        } else if vm.photosPipelineState == .pausedPower
          || vm.photosPipelineState == .pausedSchedule
        {
          Text(vm.photosPipelineState.displayLabel)
          Button("Retry backup") { vm.resumePhotosPipeline() }.disabled(vm.isRunningPhotosTask)
        } else {
          Button("Back up now") { vm.runPhotosBackfill() }.disabled(vm.isRunningPhotosTask)
        }
        if showCounts, let counts = vm.photosCounts, counts.totalBaseline > 0 {
          Text("\(counts.verifiedCount) of \(counts.totalBaseline) photos and videos verified")
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}
