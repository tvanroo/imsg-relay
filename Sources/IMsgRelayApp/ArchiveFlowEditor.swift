import RelayCore
import SwiftUI

struct ArchiveFlowEditor: View {
  @ObservedObject var vm: RelayViewModel
  @Environment(\.dismiss) private var dismiss
  @State private var draft: MultiRelayConfig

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
              Text(dest.name + (dest.enabled ? "" : " (off)")).tag(dest.id)
            }
          }
          if draft.isEnabled(source) && draft.activePrimary(for: source) == nil {
            Text("Choose an enabled destination or turn this flow off.").foregroundStyle(.orange)
          }
          if source == .photos {
            PhotosBackupStatus(
              vm: vm,
              hasUnsavedChanges: draft.photos != vm.multiConfig.photos
                || draft.destinations != vm.multiConfig.destinations)
            let others = draft.destinations.filter { $0.id != draft.photos.primaryDestinationID }
            if !others.isEmpty {
              Text("Additional copies").font(.subheadline.bold())
              ForEach(others) { destination in
                Toggle(
                  destination.name + (destination.enabled ? "" : " (off)"),
                  isOn: Binding(
                    get: { draft.photos.secondaryDestinationIDs.contains(destination.id) },
                    set: { enabled in
                      draft.photos.secondaryDestinationIDs.removeAll { $0 == destination.id }
                      if enabled { draft.photos.secondaryDestinationIDs.append(destination.id) }
                    }))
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
  }

  private var valid: Bool {
    ArchiveSource.allCases.allSatisfy {
      !draft.isEnabled($0) || draft.activePrimary(for: $0) != nil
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
      } else if vm.multiConfig.photos.enabled && vm.multiConfig.activePrimary(for: .photos) != nil {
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
