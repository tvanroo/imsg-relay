import AdditionalSourcesCore
import IMsgCore
import IMsgRelayCore
import PhotosRelayCore
import RelayCore
import RelayReadModel
import SwiftUI

// MARK: - Photos -> Archive View

struct PhotosArchiveView: View {
  @ObservedObject var vm: RelayViewModel
  @State private var newExcludedAlbum = ""
  @State private var editingDestination: DestinationConfig? = nil
  @State private var showThrottleSheet = false

  private var primaryDestination: DestinationConfig? {
    guard let id = vm.multiConfig.photos.primaryDestinationID else { return nil }
    return vm.multiConfig.destinations.first { $0.id == id }
  }

  var body: some View {
    RelayPageContainer {
      RelayPageHeader(
        title: "Apple Photos",
        subtitle:
          "Sync Apple Photos to Immich Direct API or immutable NAS archives with Live Photos, RAW+JPEG, captions, and faces."
      ) {
        HStack(spacing: 10) {
          RelayPill(
            text: vm.photosBackupPaused ? "Paused" : vm.photosPipelineState.displayLabel,
            tint: vm.photosBackupPaused
              ? .orange
              : vm.photosPipelineState == .syncing
                ? .blue : (vm.photosPipelineState.isHealthy ? .green : .red)
          )
          Button("Rate Limits…") {
            showThrottleSheet = true
          }
          .controlSize(.small)
          Toggle("Archive photos", isOn: $vm.multiConfig.photos.enabled)
            .disabled(!vm.multiConfig.photos.enabled && primaryDestination == nil)
            .toggleStyle(.switch)
            .onChange(of: vm.multiConfig.photos.enabled) { _, _ in vm.saveMultiConfig() }
        }
      }

      if vm.photosAuthorization.canReadAssets {
        PhotosBackupStatus(vm: vm, showCounts: false)
      } else {
        RelayCard(
          title: "Apple Photos Access Required",
          subtitle:
            vm.photosAuthorization == .notDetermined
            ? "Click Request Photos Access to trigger the macOS dialog and register Mac Relay in System Settings."
            : "Photos access is currently '\(vm.photosAuthorization.rawValue)'.",
          systemImage: "photo.badge.exclamationmark",
          tint: .orange
        ) {
          HStack(spacing: 10) {
            Button("Request Photos Access") { vm.requestPhotosPermission() }
              .buttonStyle(.borderedProminent)
            Button("Open Photos Settings") { vm.openPhotosSettings() }
          }
        }
      }

      pipelineControls
      backupTools

      RelayCard(title: "Excluded Albums", systemImage: "eye.slash", tint: .secondary) {
        HStack(spacing: 8) {
          TextField("", text: $newExcludedAlbum, prompt: Text("Album name to exclude"))
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
          Button("Add") {
            let t = newExcludedAlbum.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { return }
            vm.multiConfig.photos.excludedAlbumNames.append(t)
            newExcludedAlbum = ""
            vm.saveMultiConfig()
          }
          .disabled(newExcludedAlbum.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        if !vm.multiConfig.photos.excludedAlbumNames.isEmpty {
          FlowLayoutChips(items: vm.multiConfig.photos.excludedAlbumNames) { idx in
            vm.multiConfig.photos.excludedAlbumNames.remove(at: idx)
            vm.saveMultiConfig()
          }
        }
      }

      RelayCard(
        title: "Restore Sample Verification",
        subtitle: "Verify SHA-256 + XMP integrity across snapshot and independent backup copies.",
        systemImage: "checkmark.arrow.trianglehead.counterclockwise",
        tint: .purple
      ) {
        HStack(spacing: 12) {
          RelayLabeledInput("NAS Snapshot Path (optional)") {
            TextField("", text: $vm.restoreSnapshotPathInput, prompt: Text("/Volumes/Snapshot"))
          }
          RelayLabeledInput("Independent Copy Path (optional)") {
            TextField(
              "", text: $vm.restoreIndependentCopyPathInput, prompt: Text("/Volumes/Backup"))
          }
        }
        HStack {
          Stepper(
            "Sample Count: \(vm.restoreSampleCount)", value: $vm.restoreSampleCount, in: 1...50)
          Spacer()
          Button("Verify Restore Sample") { vm.runRestoreVerification() }
            .disabled(vm.isRunningPhotosTask)
        }
        if let dual = vm.lastRestoreReport {
          HStack(spacing: 12) {
            if let s = dual.snapshotReport {
              RelayPill(
                text: "Snapshot: \(s.passedCount)/\(s.sampledAssetCount) passed",
                tint: s.allPassed ? .green : .red
              )
            }
            if let c = dual.independentCopyReport {
              RelayPill(
                text: "Independent Copy: \(c.passedCount)/\(c.sampledAssetCount) passed",
                tint: c.allPassed ? .green : .red
              )
            }
          }
        }
      }
    }
    .sheet(item: $editingDestination) { dest in
      DestinationEditorSheet(vm: vm, existing: dest)
    }
    .sheet(isPresented: $showThrottleSheet) {
      RelayThrottleSettingsSheet(vm: vm)
    }
  }
}

extension PhotosArchiveView {
  private var pipelineControls: some View {
    RelayCard(
      title: "Primary Destination & Pipeline Controls",
      systemImage: primaryDestination?.kind.systemImage ?? "photo.on.rectangle.angled",
      tint: primaryDestination?.kind.tintColor ?? .blue
    ) {
      HStack(alignment: .bottom, spacing: 10) {
        VStack(alignment: .leading, spacing: 5) {
          Text("Primary Destination")
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
          Picker(
            "",
            selection: Binding(
              get: { vm.multiConfig.photos.primaryDestinationID ?? "" },
              set: { newVal in
                vm.multiConfig.selectPrimary(newVal.isEmpty ? nil : newVal, for: .photos)
                vm.saveMultiConfig()
              }
            )
          ) {
            Text("(Select destination)").tag("")
            ForEach(vm.multiConfig.destinations) { d in
              Text("\(d.name) [\(d.kind.displayName)]").tag(d.id)
            }
          }
          .labelsHidden()
          .disabled(vm.isRunningPhotosTask)
        }

        if let primary = primaryDestination {
          Button("Edit Primary") {
            editingDestination = primary
          }
        }
      }

      HStack(spacing: 14) {
        RelayLabeledInput("Pilot Album Name (Pass 1)") {
          TextField("", text: $vm.multiConfig.photos.pilotAlbumName, prompt: Text("e.g. Pilot"))
            .onChange(of: vm.multiConfig.photos.pilotAlbumName) { _, _ in vm.saveMultiConfig() }
        }

        Stepper(
          "Batch Size: \(vm.multiConfig.photos.batchSize)",
          value: $vm.multiConfig.photos.batchSize,
          in: 10...200,
          step: 10
        )
        .onChange(of: vm.multiConfig.photos.batchSize) { _, _ in vm.saveMultiConfig() }

        Stepper(
          "Disk Floor: \(Int(vm.multiConfig.photos.stagingMinFreeGB)) GB",
          value: $vm.multiConfig.photos.stagingMinFreeGB,
          in: 1...100,
          step: 1
        )
        .onChange(of: vm.multiConfig.photos.stagingMinFreeGB) { _, _ in vm.saveMultiConfig() }
      }

      Divider().padding(.vertical, 2)

      LazyVGrid(
        columns: [GridItem(.flexible()), GridItem(.flexible())],
        alignment: .leading,
        spacing: 10
      ) {
        Toggle("Watch live Photo library changes", isOn: $vm.multiConfig.photos.liveWatchEnabled)
          .onChange(of: vm.multiConfig.photos.liveWatchEnabled) { _, _ in vm.saveMultiConfig() }
        Toggle("Exclude Hidden Photos", isOn: $vm.multiConfig.photos.excludeHidden)
          .onChange(of: vm.multiConfig.photos.excludeHidden) { _, _ in vm.saveMultiConfig() }
        Toggle(
          "Download cloud-only iCloud originals on demand",
          isOn: $vm.multiConfig.photos.allowNetworkDownloadForCloudOriginals
        )
        .onChange(of: vm.multiConfig.photos.allowNetworkDownloadForCloudOriginals) { _, _ in
          vm.saveMultiConfig()
        }
      }
      .font(.callout)
    }
  }

  private var backupTools: some View {
    RelayCard(
      title: "Backup tools",
      systemImage: "play.circle.fill",
      tint: .green
    ) {
      HStack(spacing: 8) {
        Button("Run Pilot") { vm.runPhotosPilot() }
          .buttonStyle(.borderedProminent)
          .disabled(vm.isRunningPhotosTask || vm.multiConfig.photos.pilotAlbumName.isEmpty)

        Button("Re-run Idempotency") { vm.runPhotosPilot() }
          .disabled(vm.isRunningPhotosTask || vm.multiConfig.photos.pilotAlbumName.isEmpty)

        Button("Reconcile Now") { vm.runPhotosReconcile() }
          .disabled(vm.isRunningPhotosTask)

        if let primary = primaryDestination, primary.kind == .immich {
          Button("Two-Way Sync Now") { vm.runImmichTwoWaySync() }
            .disabled(
              vm.isRunningPhotosTask || !ImmichTwoWaySyncOptions(from: primary).anyEnabled)
        }

      }
      if vm.isRunningPhotosTask {
        Button("Stop", role: .destructive) { vm.cancelPhotosTask() }
          .controlSize(.small)
      }

      if let counts = vm.photosCounts, counts.totalBaseline > 0 {
        let fraction = min(1.0, Double(counts.verifiedCount) / Double(counts.totalBaseline))
        VStack(alignment: .leading, spacing: 4) {
          ProgressView(value: fraction)
            .progressViewStyle(.linear)
          HStack {
            Text(
              "\(counts.verifiedCount) / \(counts.totalBaseline) verified (\(Int((fraction * 100).rounded()))%)"
            )
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            Spacer()
            if let prog = vm.photosProgress {
              let isCheckingOnly = prog.bytesTransferredInRun == 0
              if let ipm = prog.itemsPerMinute, ipm > 0 {
                Text(
                  isCheckingOnly
                    ? String(format: "Checking %.0f/min", ipm)
                    : String(format: "%.1f uploaded/min", ipm)
                )
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
              }
              if !isCheckingOnly, let bps = prog.bytesPerSecond, bps > 0 {
                Text(String(format: "%.1f MB/s", bps / 1_048_576.0))
                  .font(.caption.monospacedDigit())
                  .foregroundStyle(.secondary)
              }
            }
          }
        }
      }

      if !vm.photosTaskMessage.isEmpty && !vm.photosBackupPaused {
        Text(vm.photosTaskMessage)
          .font(.caption)
          .foregroundStyle(.secondary)
          .textSelection(.enabled)
      }

      if let twoWay = vm.lastTwoWaySyncReport {
        Text(
          """
          Last Immich 2-Way Sync: imported=\(twoWay.importedAssets), \
          favorites=\(twoWay.favoritesSyncedToApple), dates/GPS=\(twoWay.datesOrLocationsSyncedToApple), \
          albums=\(twoWay.albumsSyncedToApple), errors=\(twoWay.errors.count)
          """
        )
        .font(.caption)
        .foregroundStyle(twoWay.errors.isEmpty ? .green : .orange)
      }

      if let counts = vm.photosCounts {
        LazyVGrid(
          columns: [
            GridItem(.flexible(), spacing: 10),
            GridItem(.flexible(), spacing: 10),
            GridItem(.flexible(), spacing: 10),
          ],
          spacing: 10
        ) {
          RelayMetricTile(title: "Baseline Total", value: "\(counts.totalBaseline)")
          RelayMetricTile(title: "Verified", value: "\(counts.verifiedCount)", tint: .green)
          RelayMetricTile(
            title: "Pending",
            value: "\(counts.pendingCount + counts.discoveredCount)",
            tint: (counts.pendingCount + counts.discoveredCount) > 0 ? .orange : .primary
          )
          RelayMetricTile(title: "Excluded", value: "\(counts.excludedCount)", tint: .secondary)
          RelayMetricTile(
            title: "Conflicts",
            value: "\(counts.conflictCount)",
            tint: counts.conflictCount > 0 ? .red : .primary
          )
          RelayMetricTile(
            title: "Source-Deleted Kept",
            value: "\(counts.sourceDeletedRetainedCount)"
          )
        }
      }

      if let report = vm.lastReconciliationReport {
        if let oldest = report.oldestPendingItem {
          Text("Oldest pending: \(oldest.assetID) (\(oldest.reason?.rawValue ?? "pending"))")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        if !report.missingComponents.isEmpty {
          Text(
            "Missing components: \(report.missingComponents.count) asset(s) waiting on cloud/missing originals"
          )
          .font(.caption)
          .foregroundStyle(.orange)
        }
        if let path = report.reportFilePath {
          Text("Saved report: \(path)")
            .font(.caption2.monospaced())
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
        }
      }
    }
  }
}

private struct FlowLayoutChips: View {
  let items: [String]
  let onDelete: (Int) -> Void

  var body: some View {
    HStack(spacing: 8) {
      ForEach(Array(items.enumerated()), id: \.offset) { idx, album in
        HStack(spacing: 4) {
          Text(album).font(.caption)
          Button {
            onDelete(idx)
          } label: {
            Image(systemName: "xmark.circle.fill")
              .font(.caption2)
              .foregroundStyle(.secondary)
          }
          .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.quaternary.opacity(0.6), in: Capsule())
      }
    }
  }
}
