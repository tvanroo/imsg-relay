import RelayCore
import SwiftUI

/// Navigation context only. Opening a flow must never change its primary or its saved copies.
struct ArchiveFocus: Hashable {
  let source: ArchiveSource
  let storageID: String?

  var sources: [ArchiveSource] {
    [source] + ArchiveSource.allCases.filter { $0 != source }
  }

  func route(for row: ArchiveSource) -> CopyRoute? {
    guard row == source, let storageID else { return nil }
    return CopyRoute(from: row.endpoint, to: .storage(storageID))
  }

  func additionalCopy(for row: ArchiveSource, in draft: MultiRelayConfig) -> DestinationConfig? {
    guard row == source, let storageID, let primary = draft.primaryID(for: row),
      primary != storageID
    else { return nil }
    return draft.destinations.first { $0.id == storageID && row.accepts($0.kind) }
  }
}

extension MultiRelayConfig {
  func unavailableStorageLabel(for source: ArchiveSource) -> String? {
    guard let id = primaryID(for: source) else { return nil }
    guard let storage = destinations.first(where: { $0.id == id }) else {
      return "Missing destination"
    }
    return source.accepts(storage.kind) ? nil : "Incompatible storage"
  }
}

extension PipelineState {
  // This status describes the shared backup, not an individual storage device.
  var backupInterruption: (badge: String, guidance: String)? {
    switch self {
    case .pausedPower:
      (
        "Power settings",
        "Connect this Mac to power or turn off Low Power Mode. The backup resumes when power settings allow it."
      )
    case .pausedSchedule:
      (displayLabel, "The photo backup resumes when quiet hours and power settings allow it.")
    case .pausedDiskFull:
      ("Backup paused", "Check free space on this Mac and your storage, then retry the backup.")
    case .destinationOffline:
      ("Check storage", "Reconnect your photo storage, then retry the backup.")
    case .error:
      ("Check Photos", "Check Apple Photos and your storage, then retry the backup.")
    default:
      nil
    }
  }
}

struct ArchiveFlowEditor: View {
  @ObservedObject var vm: RelayViewModel
  @Environment(\.dismiss) private var dismiss
  @State private var draft: MultiRelayConfig
  @State private var baseline: MultiRelayConfig
  @State private var selection: RouteEditorSelection?

  private let focus: ArchiveFocus?

  init(vm: RelayViewModel, focus: ArchiveFocus? = nil) {
    self.focus = focus
    self.vm = vm
    _draft = State(initialValue: vm.multiConfig)
    _baseline = State(initialValue: vm.multiConfig)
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
      ForEach(focus?.sources ?? ArchiveSource.allCases, id: \.self) { source in
        RelayCard {
          HStack {
            Text(source.rawValue).font(.headline)
            Spacer()
            Button("Configure routes…") {
              selection = RouteEditorSelection(
                endpoint: source.endpoint, route: focus?.route(for: source))
            }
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
            if let id = draft.primaryID(for: source),
              let label = draft.unavailableStorageLabel(for: source)
            {
              Text(label).tag(id).disabled(true)
            }
            Text("None").tag("")
            ForEach(draft.destinations.filter { source.accepts($0.kind) }) { dest in
              Text(draft.storageLabel(dest) + (dest.enabled ? "" : " (off)")).tag(dest.id)
            }
          }
          if draft.unavailableStorageLabel(for: source) != nil
            || (draft.isEnabled(source) && draft.primaryID(for: source) == nil)
          {
            Text(
              draft.destinations.contains(where: { source.accepts($0.kind) })
                ? "Choose a destination above, then save your changes."
                : "Add compatible storage in Connections, then choose it here."
            )
            .foregroundStyle(.orange)
          } else if draft.isEnabled(source), let id = draft.primaryID(for: source),
            draft.destinations.contains(where: { $0.id == id && !$0.enabled })
          {
            HStack {
              Text("This storage connection is off.").foregroundStyle(.orange)
              NavigationLink("Open storage…", value: EditorTarget(.destinations, id))
                .disabled(draft != vm.multiConfig)
            }
          } else if draft.isEnabled(source), let id = draft.primaryID(for: source),
            draft.activePrimary(for: source) == nil
          {
            HStack {
              Text("The primary route is blocked.").foregroundStyle(.orange)
              Button("Review primary route…") {
                selection = RouteEditorSelection(
                  endpoint: source.endpoint,
                  route: CopyRoute(from: source.endpoint, to: .storage(id)))
              }
              .disabled(draft != vm.multiConfig)
            }
          }
          if source == .photos {
            PhotosBackupStatus(
              vm: vm,
              hasUnsavedChanges: draft.photos != vm.multiConfig.photos
                || draft.destinations != vm.multiConfig.destinations)
          }
          let selected = focus?.additionalCopy(for: source, in: draft)
          if let selected {
            Text("Additional copy").font(.subheadline).foregroundStyle(.secondary)
            copyToggle(selected, for: source)
          }
          let others = draft.destinations.filter {
            $0.id != draft.primaryID(for: source) && $0.id != selected?.id
              && source.accepts($0.kind)
          }
          if !others.isEmpty && draft.hasCompatiblePrimary(for: source) {
            let count = others.filter { draft.routes(source, to: $0.id) }.count
            let title = selected == nil ? "Additional copies" : "Other copies"
            DisclosureGroup("\(title) (\(count))") {
              LazyVStack(alignment: .leading) {
                ForEach(others) { destination in
                  copyToggle(destination, for: source)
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
    .onAppear { if draft == baseline { refreshDraft() } }
    .onChange(of: vm.multiConfig) { _, _ in
      if draft == baseline { refreshDraft() }
    }
    .sheet(item: $selection, onDismiss: refreshDraft) { selected in
      CopyRouteEditor(vm: vm, endpoint: selected.endpoint, focusedRoute: selected.route, open: nil)
    }
  }

  private func copyToggle(_ destination: DestinationConfig, for source: ArchiveSource) -> some View
  {
    Toggle(
      draft.storageLabel(destination) + (destination.enabled ? "" : " (off)"),
      isOn: Binding(
        get: { draft.routes(source, to: destination.id) },
        set: { draft.setRoute($0, from: source, to: destination.id) }))
  }

  private func refreshDraft() {
    baseline = vm.multiConfig
    draft = baseline
  }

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
        } else if !vm.photosBackupPaused, !vm.waitingPhotoStorage.isEmpty {
          let names = vm.multiConfig.destinations.filter { vm.waitingPhotoStorage.contains($0.id) }
            .map { vm.multiConfig.storageLabel($0) }.joined(separator: ", ")
          Label("Waiting for storage", systemImage: "externaldrive.badge.exclamationmark")
            .font(.headline)
          Text("Reconnect \(names). Mac Relay will catch up automatically.")
            .fixedSize(horizontal: false, vertical: true)
          Button("Pause backup") { vm.pausePhotosPipeline() }.disabled(vm.isRunningPhotosTask)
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
        } else if let issue = vm.photosPipelineState.backupInterruption {
          Text(issue.guidance).fixedSize(horizontal: false, vertical: true)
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
