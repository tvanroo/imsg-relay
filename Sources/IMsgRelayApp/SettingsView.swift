import AdditionalSourcesCore
import IMsgCore
import IMsgRelayCore
import PhotosRelayCore
import RelayCore
import SwiftUI

enum SidebarSection: String, CaseIterable, Identifiable {
  case overview = "Overview"
  case messagesGmail = "Messages -> Gmail"
  case photosArchive = "Photos -> Archive"
  case destinations = "Destinations"
  case additionalSources = "Additional Sources"
  case activityReports = "Activity & Reports"
  case readme = "README & Guide"

  var id: String { rawValue }

  var icon: String {
    switch self {
    case .overview: return "gauge.with.dots.needle.33percent"
    case .messagesGmail: return "bubble.left.and.text.bubble.right"
    case .photosArchive: return "photo.on.rectangle.angled"
    case .destinations: return "externaldrive.connected.to.line.below"
    case .additionalSources: return "tray.full"
    case .activityReports: return "doc.text.magnifyingglass"
    case .readme: return "book.pages"
    }
  }
}

struct SettingsView: View {
  @ObservedObject var vm: RelayViewModel
  @State private var selection: SidebarSection? = .overview

  var body: some View {
    NavigationSplitView {
      List(SidebarSection.allCases, selection: $selection) { section in
        Label(section.rawValue, systemImage: section.icon)
          .tag(section)
      }
      .navigationSplitViewColumnWidth(min: 190, ideal: 215, max: 250)
    } detail: {
      Group {
        switch selection ?? .overview {
        case .overview:
          OverviewDashboardView(vm: vm)
        case .messagesGmail:
          MessagesRelaySectionView(vm: vm)
        case .photosArchive:
          PhotosArchiveView(vm: vm)
        case .destinations:
          DestinationsManagerView(vm: vm)
        case .additionalSources:
          AdditionalSourcesView(vm: vm)
        case .activityReports:
          ActivityAndReportsView(vm: vm)
        case .readme:
          ReadmeGuideView(vm: vm)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .frame(minWidth: 920, minHeight: 640)
    .overlay(alignment: .bottom) {
      if let err = vm.lastError {
        HStack(spacing: 10) {
          Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(.yellow)
          Text(friendlyErrorText(err))
            .font(.caption)
            .lineLimit(3)
          Spacer()
          if err.contains("code: 23")
            || err.localizedCaseInsensitiveContains("authorization denied")
          {
            Button("Open Full Disk Access") {
              vm.openFullDiskAccessSettings()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
          } else if err.localizedCaseInsensitiveContains("photos")
            && (err.localizedCaseInsensitiveContains("denied")
              || err.localizedCaseInsensitiveContains("not been granted")
              || err.localizedCaseInsensitiveContains("not_determined"))
          {
            Button("Grant Photos Access") {
              vm.requestPhotosPermission()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            Button("Open Photos Settings") {
              vm.openPhotosSettings()
            }
            .controlSize(.small)
          } else if let url = vm.extractActivationURL(from: err) {
            Button("Enable API in Google Cloud") {
              #if os(macOS)
                NSWorkspace.shared.open(url)
              #endif
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
          }
          Button("Dismiss") { vm.lastError = nil }
            .buttonStyle(.borderless)
            .font(.caption)
        }
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .padding(12)
      }
    }
  }

  private func friendlyErrorText(_ raw: String) -> String {
    if raw.contains("code: 23") || raw.localizedCaseInsensitiveContains("authorization denied") {
      return
        "Full Disk Access required to read Messages (chat.db). Enable Mac Relay (com.mac-relay.app) in System Settings -> Privacy & Security -> Full Disk Access, then quit & reopen."
    }
    if raw.contains("SERVICE_DISABLED") {
      return
        "A required Google Cloud API (Gmail API or People API) is disabled in your project. Click Enable API in Google Cloud, wait ~30s, and retry."
    }
    return raw
  }
}

// MARK: - Overview Dashboard

private struct OverviewDashboardView: View {
  @ObservedObject var vm: RelayViewModel

  var body: some View {
    Form {
      if let mig = vm.migrationReport, mig.legacyConfigDetected || mig.legacyStateDBDetected {
        Section("Legacy Continuity (com.imsg-relay.app -> com.mac-relay.app)") {
          HStack(spacing: 10) {
            Image(systemName: "checkmark.shield.fill")
              .foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 2) {
              Text("Existing Messages -> Gmail state preserved automatically.")
                .fontWeight(.medium)
              Text(
                "Using existing state DB (\(vm.multiConfig.legacyStateDatabasePath)) and Keychain OAuth credentials. Only a one-time macOS TCC toggle for Mac Relay (com.mac-relay.app) is needed below."
              )
              .font(.caption)
              .foregroundStyle(.secondary)
            }
          }
        }
      }

      Section("Permissions Bootstrap & Persistent Health Check (com.mac-relay.app)") {
        PermissionRow(
          granted: vm.fullDiskAccessGranted,
          title: vm.fullDiskAccessGranted
            ? "1. Full Disk Access: Granted"
            : "1. Full Disk Access: Required for Messages (chat.db), Photos.sqlite, & Notes",
          secondaryLabel: vm.fullDiskAccessGranted ? nil : "Reveal App",
          secondaryAction: { vm.revealAppInFinder() },
          actionLabel: "Open Settings",
          action: { vm.openFullDiskAccessSettings() }
        )
        PermissionRow(
          granted: vm.contactsAuthorized,
          title:
            vm.contactsAuthorized
            ? "2. Apple Contacts: Authorized (\(vm.indexedContactHandles) handles indexed)"
            : "2. Apple Contacts: Permission required for names & snapshots",
          secondaryLabel: vm.contactsAuthorized ? nil : "Prompt Access",
          secondaryAction: { vm.requestContactsPermission() },
          actionLabel: "Open Settings",
          action: { vm.openContactsSettings() }
        )
        PermissionRow(
          granted: vm.photosAuthorization.canReadAssets,
          title: vm.photosAuthorization.canReadAssets
            ? "3. Apple Photos: Authorized (\(vm.photosAuthorization.rawValue))"
            : (vm.photosAuthorization == .notDetermined
              ? "3. Apple Photos: Not prompted yet — click Prompt Access to register in System Settings"
              : "3. Apple Photos: \(vm.photosAuthorization.rawValue) — enable in System Settings -> Photos"),
          secondaryLabel: vm.photosAuthorization.canReadAssets ? nil : "Prompt Access",
          secondaryAction: { vm.requestPhotosPermission() },
          actionLabel: "Open Settings",
          action: { vm.openPhotosSettings() }
        )
        HStack {
          Button("Request & Verify All Permissions") {
            Task { await vm.bootstrapPermissions(interactive: true) }
          }
          .buttonStyle(.borderedProminent)
          .disabled(vm.isBootstrappingPermissions)

          if !vm.fullDiskAccessGranted {
            Button("Relaunch App") {
              vm.relaunchApp()
            }
          }

          Spacer()

          if let last = vm.lastHealthCheckAt {
            Text("Health monitor active • checked \(last, style: .relative)")
              .font(.caption2)
              .foregroundStyle(.secondary)
          }
        }
        Toggle("Messages Relay Enabled", isOn: $vm.multiConfig.messagesGmailEnabled)
          .onChange(of: vm.multiConfig.messagesGmailEnabled) { _, _ in vm.saveMultiConfig() }
      }

      Section("Pipeline Health (Fault-Isolated)") {
        if vm.pipelineSnapshots.isEmpty {
          Text("Messages -> Gmail: \(vm.statusMessage)")
            .font(.callout)
        } else {
          ForEach(vm.pipelineSnapshots) { snap in
            HStack {
              Circle()
                .fill(snap.state.isHealthy ? .green : .orange)
                .frame(width: 9, height: 9)
              VStack(alignment: .leading, spacing: 2) {
                Text(snap.displayName).fontWeight(.medium)
                Text("State: \(snap.state.rawValue) • Pending: \(snap.pendingCount)")
                  .font(.caption)
                  .foregroundStyle(.secondary)
                if let err = snap.errorMessage {
                  Text(err).font(.caption2).foregroundStyle(.red)
                }
              }
              Spacer()
              if let delivered = snap.lastVerifiedDeliveryAt {
                Text(delivered, style: .relative)
                  .font(.caption2)
                  .foregroundStyle(.secondary)
              }
            }
          }
        }
      }

      Section("Off-NAS Backup Marker Status") {
        if let offNAS = vm.offNASStatus {
          HStack {
            Image(
              systemName: offNAS.state == .ok ? "checkmark.icloud.fill" : "exclamationmark.icloud"
            )
            .foregroundStyle(offNAS.state == .ok ? .green : .orange)
            VStack(alignment: .leading, spacing: 2) {
              Text("State: \(offNAS.state.rawValue)")
                .fontWeight(.medium)
              Text(offNAS.detail)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }
        } else {
          Text(
            "Configure a primary NAS archive path (and optionally run scripts/write-offnas-status.sh from your NAS backup job) to monitor off-NAS replication health."
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }
      }
    }
    .formStyle(.grouped)
  }
}

private struct PermissionRow: View {
  let granted: Bool
  let title: String
  var secondaryLabel: String? = nil
  var secondaryAction: (() -> Void)? = nil
  let actionLabel: String
  let action: () -> Void

  var body: some View {
    HStack {
      Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
        .foregroundStyle(granted ? .green : .orange)
      Text(title)
      Spacer()
      if !granted {
        if let secondaryLabel, let secondaryAction {
          Button(secondaryLabel, action: secondaryAction)
        }
        Button(actionLabel, action: action)
      }
    }
  }
}

// MARK: - Messages -> Gmail Section (All Original Controls Preserved)

private struct MessagesRelaySectionView: View {
  @ObservedObject var vm: RelayViewModel

  var body: some View {
    TabView {
      AccountTabView(vm: vm)
        .tabItem { Label("Account", systemImage: "person.crop.circle.badge.checkmark") }
      GmailThreadingTabView(vm: vm)
        .tabItem { Label("Gmail", systemImage: "envelope.badge") }
      FiltersTabView(vm: vm)
        .tabItem { Label("Filters", systemImage: "line.3.horizontal.decrease.circle") }
      AttachmentsTabView(vm: vm)
        .tabItem { Label("Attachments", systemImage: "paperclip") }
      ContactsSyncTabView(vm: vm)
        .tabItem { Label("Contacts", systemImage: "person.2.wave.2") }
      OperationsTabView(vm: vm)
        .tabItem { Label("Backfill & Logs", systemImage: "clock.arrow.circlepath") }
    }
    .padding(12)
  }
}

// MARK: - Photos -> Archive View

private struct PhotosArchiveView: View {
  @ObservedObject var vm: RelayViewModel
  @State private var newExcludedAlbum = ""

  var body: some View {
    Form {
      if !vm.photosAuthorization.canReadAssets {
        Section("Apple Photos Access Required") {
          HStack(spacing: 10) {
            Image(systemName: "photo.badge.exclamationmark")
              .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
              Text(
                vm.photosAuthorization == .notDetermined
                  ? "Photos access has not been requested yet."
                  : "Photos access is currently '\(vm.photosAuthorization.rawValue)'."
              )
              .fontWeight(.medium)
              Text(
                "Click Request Photos Access to trigger the macOS permission prompt (which also registers Mac Relay in System Settings -> Privacy & Security -> Photos)."
              )
              .font(.caption)
              .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Request Photos Access") { vm.requestPhotosPermission() }
              .buttonStyle(.borderedProminent)
            Button("Open Photos Settings") { vm.openPhotosSettings() }
          }
        }
      }

      Section("Apple Photos Pipeline Settings") {
        Toggle("Enable Apple Photos -> Archive pipeline", isOn: $vm.multiConfig.photos.enabled)
          .onChange(of: vm.multiConfig.photos.enabled) { _, _ in vm.saveMultiConfig() }

        Toggle(
          "Watch live Photo library changes (new photos, edits, deletions)",
          isOn: $vm.multiConfig.photos.liveWatchEnabled
        )
        .onChange(of: vm.multiConfig.photos.liveWatchEnabled) { _, _ in vm.saveMultiConfig() }

        Picker(
          "Primary Destination",
          selection: Binding(
            get: { vm.multiConfig.photos.primaryDestinationID ?? "" },
            set: { newVal in
              vm.multiConfig.photos.primaryDestinationID = newVal.isEmpty ? nil : newVal
              vm.saveMultiConfig()
            }
          )
        ) {
          Text("(Select destination)").tag("")
          ForEach(vm.multiConfig.destinations) { d in
            Text("\(d.name) [\(d.kind.displayName)]").tag(d.id)
          }
        }

        TextField(
          "Pilot Album Name (Pass 1)",
          text: $vm.multiConfig.photos.pilotAlbumName,
          prompt: Text("e.g. Pilot")
        )
        .textFieldStyle(.roundedBorder)
        .onChange(of: vm.multiConfig.photos.pilotAlbumName) { _, _ in vm.saveMultiConfig() }

        Toggle("Exclude Hidden Photos", isOn: $vm.multiConfig.photos.excludeHidden)
          .onChange(of: vm.multiConfig.photos.excludeHidden) { _, _ in vm.saveMultiConfig() }

        Toggle(
          "Allow iCloud network download for cloud-only originals",
          isOn: $vm.multiConfig.photos.allowNetworkDownloadForCloudOriginals
        )
        .onChange(of: vm.multiConfig.photos.allowNetworkDownloadForCloudOriginals) { _, _ in
          vm.saveMultiConfig()
        }

        Stepper(
          "Bounded backfill batch size: \(vm.multiConfig.photos.batchSize) assets",
          value: $vm.multiConfig.photos.batchSize,
          in: 10...200,
          step: 10
        )
        .onChange(of: vm.multiConfig.photos.batchSize) { _, _ in vm.saveMultiConfig() }

        Stepper(
          "Staging disk free floor: \(Int(vm.multiConfig.photos.stagingMinFreeGB)) GB",
          value: $vm.multiConfig.photos.stagingMinFreeGB,
          in: 1...100,
          step: 1
        )
        .onChange(of: vm.multiConfig.photos.stagingMinFreeGB) { _, _ in vm.saveMultiConfig() }
      }

      Section("Excluded Albums") {
        HStack {
          TextField("Album name to exclude", text: $newExcludedAlbum)
            .textFieldStyle(.roundedBorder)
          Button("Add") {
            let t = newExcludedAlbum.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { return }
            vm.multiConfig.photos.excludedAlbumNames.append(t)
            newExcludedAlbum = ""
            vm.saveMultiConfig()
          }
        }
        ForEach(Array(vm.multiConfig.photos.excludedAlbumNames.enumerated()), id: \.offset) {
          idx, album in
          HStack {
            Text(album)
            Spacer()
            Button(role: .destructive) {
              vm.multiConfig.photos.excludedAlbumNames.remove(at: idx)
              vm.saveMultiConfig()
            } label: {
              Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
          }
        }
      }

      Section("Pass 1 / Pass 3 Execution & Reconciliation") {
        HStack {
          Button("Run Pilot") { vm.runPhotosPilot() }
            .buttonStyle(.borderedProminent)
            .disabled(vm.isRunningPhotosTask || vm.multiConfig.photos.pilotAlbumName.isEmpty)

          Button("Re-run Idempotency Check") { vm.runPhotosPilot() }
            .disabled(vm.isRunningPhotosTask || vm.multiConfig.photos.pilotAlbumName.isEmpty)

          Button("Baseline & Backfill") { vm.runPhotosBackfill() }
            .disabled(vm.isRunningPhotosTask)

          Button("Reconcile Now") { vm.runPhotosReconcile() }
            .disabled(vm.isRunningPhotosTask)

          if let primaryID = vm.multiConfig.photos.primaryDestinationID,
            let primaryCfg = vm.multiConfig.destinations.first(where: { $0.id == primaryID }),
            primaryCfg.kind == .immich
          {
            Button("Two-Way Sync Now") { vm.runImmichTwoWaySync() }
              .disabled(
                vm.isRunningPhotosTask || !ImmichTwoWaySyncOptions(from: primaryCfg).anyEnabled)
          }

          if vm.isRunningPhotosTask {
            ProgressView().controlSize(.small)
          }
        }

        if let twoWay = vm.lastTwoWaySyncReport {
          Text(
            "Last Immich 2-Way Sync: imported=\(twoWay.importedAssets), favorites=\(twoWay.favoritesSyncedToApple), dates/GPS=\(twoWay.datesOrLocationsSyncedToApple), albums=\(twoWay.albumsSyncedToApple), errors=\(twoWay.errors.count)"
          )
          .font(.caption)
          .foregroundStyle(twoWay.errors.isEmpty ? .green : .orange)
        }

        if !vm.photosTaskMessage.isEmpty {
          Text(vm.photosTaskMessage)
            .font(.caption)
            .foregroundStyle(.secondary)
        }

        if let counts = vm.photosCounts {
          LabeledContent("Baseline Total", value: "\(counts.totalBaseline)")
          LabeledContent("Verified", value: "\(counts.verifiedCount)")
          LabeledContent("Pending", value: "\(counts.pendingCount + counts.discoveredCount)")
          LabeledContent("Excluded", value: "\(counts.excludedCount)")
          LabeledContent("Conflicts (Not Overwritten)", value: "\(counts.conflictCount)")
          LabeledContent(
            "Retained After Source Delete", value: "\(counts.sourceDeletedRetainedCount)")
          if let last = counts.lastVerifiedDeliveryAt {
            LabeledContent("Last Verified Delivery", value: last.formatted())
          }
        }

        if let report = vm.lastReconciliationReport {
          if let oldest = report.oldestPendingItem {
            LabeledContent(
              "Oldest Pending Item",
              value: "\(oldest.assetID) (\(oldest.reason?.rawValue ?? "pending"))"
            )
          }
          if !report.missingComponents.isEmpty {
            Text(
              "Missing Components: \(report.missingComponents.count) asset(s) waiting on cloud/missing originals"
            )
            .font(.caption)
            .foregroundStyle(.orange)
          }
          if let path = report.reportFilePath {
            Text("Saved report: \(path)")
              .font(.caption2)
              .textSelection(.enabled)
          }
        }
      }

      Section("Restore Sample Verification (Snapshot + Independent Copy)") {
        TextField("NAS Snapshot Path (optional)", text: $vm.restoreSnapshotPathInput)
          .textFieldStyle(.roundedBorder)
        TextField("Independent Copy Path (optional)", text: $vm.restoreIndependentCopyPathInput)
          .textFieldStyle(.roundedBorder)
        HStack {
          Stepper(
            "Sample Count: \(vm.restoreSampleCount)", value: $vm.restoreSampleCount, in: 1...50)
          Button("Verify Restore Sample") { vm.runRestoreVerification() }
            .disabled(vm.isRunningPhotosTask)
        }
        if let dual = vm.lastRestoreReport {
          if let s = dual.snapshotReport {
            Text(
              "Snapshot: \(s.passedCount)/\(s.sampledAssetCount) passed (\(s.failedCount) failed)"
            )
            .font(.caption)
            .foregroundStyle(s.allPassed ? .green : .red)
          }
          if let c = dual.independentCopyReport {
            Text(
              "Independent Copy: \(c.passedCount)/\(c.sampledAssetCount) passed (\(c.failedCount) failed)"
            )
            .font(.caption)
            .foregroundStyle(c.allPassed ? .green : .red)
          }
        }
      }
    }
    .formStyle(.grouped)
  }
}

// MARK: - Destinations Manager View

private struct DestinationsManagerView: View {
  @ObservedObject var vm: RelayViewModel
  @State private var newName = ""
  @State private var newKind: DestinationKind = .immich
  @State private var newPath = ""
  @State private var newArchiveSubpath = "mac-relay-archive"
  @State private var newAutoMountEnabled = true
  @State private var newDraftEndpoints: [NetworkShareEndpoint] = []
  @State private var draftEndpointLabel = ""
  @State private var draftEndpointURL = ""
  @State private var appendLabelByDest: [String: String] = [:]
  @State private var appendURLByDest: [String: String] = [:]
  @State private var appendImmichAPIKeyByDest: [String: String] = [:]
  @State private var newVolumeUUID = ""
  @State private var requireNetworkMount = true
  @State private var immichDeviceID = "mac-relay"
  @State private var immichAPIKey = ""
  @State private var immichSyncAlbums = true
  @State private var immichSyncStacks = true
  @State private var immichSyncTags = true
  @State private var immichSyncPeopleAndFaces = true
  @State private var immichTwoWayImportNewAssets = false
  @State private var immichTwoWayFavorites = false
  @State private var immichTwoWayAlbums = false
  @State private var immichTwoWayDatesAndLocations = false
  @State private var s3Endpoint = ""
  @State private var s3Bucket = ""
  @State private var s3Region = "us-east-1"
  @State private var s3Prefix = "mac-relay"
  @State private var s3AccessKey = ""
  @State private var s3SecretKey = ""
  @State private var resticRepo = ""
  @State private var resticPassword = ""

  var body: some View {
    Form {
      Section("Configured Destinations") {
        if vm.multiConfig.destinations.isEmpty {
          Text(
            "No destinations configured yet. Add a Network Share (NFS / SMB with multi-address failover), local APFS volume, S3/B2 bucket, or Restic repo below."
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        } else {
          ForEach(vm.multiConfig.destinations) { dest in
            VStack(alignment: .leading, spacing: 6) {
              HStack {
                Text(dest.name).fontWeight(.semibold)
                Text("[\(dest.kind.displayName)]").font(.caption).foregroundStyle(.secondary)
                if vm.multiConfig.photos.primaryDestinationID == dest.id {
                  Text("PHOTOS PRIMARY")
                    .font(.caption2.bold())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.blue.opacity(0.18), in: Capsule())
                    .foregroundStyle(.blue)
                }
                Spacer()
                if vm.multiConfig.photos.primaryDestinationID != dest.id {
                  Button("Set Photos Primary") {
                    vm.setPrimaryPhotosDestination(dest.id)
                  }
                }
                Button(
                  dest.kind == .smbNAS && !dest.shareEndpoints.isEmpty
                    ? "Test & Auto-Mount"
                    : (dest.kind == .immich ? "Test Immich API" : "Test Health")
                ) {
                  vm.testDestinationHealth(dest)
                }
                Button(role: .destructive) {
                  vm.multiConfig.destinations.removeAll { $0.id == dest.id }
                  if vm.multiConfig.photos.primaryDestinationID == dest.id {
                    vm.multiConfig.photos.primaryDestinationID =
                      vm.multiConfig.destinations.first?.id
                  }
                  vm.saveMultiConfig()
                } label: {
                  Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
              }
              Text(destinationSubtitle(dest))
                .font(.caption)
                .foregroundStyle(.secondary)

              if dest.kind == .immich,
                let idx = vm.multiConfig.destinations.firstIndex(where: { $0.id == dest.id })
              {
                ForEach(dest.immichEndpoints) { ep in
                  HStack {
                    Text("• [\(ep.label)] \(ep.shareURL)")
                      .font(.caption2.monospaced())
                      .textSelection(.enabled)
                    Spacer()
                    Button(role: .destructive) {
                      vm.removeImmichEndpoint(from: dest.id, endpointID: ep.id)
                    } label: {
                      Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                  }
                }
                HStack(spacing: 6) {
                  TextField(
                    "Label (e.g. Tailscale)",
                    text: Binding(
                      get: { appendLabelByDest[dest.id] ?? "" },
                      set: { appendLabelByDest[dest.id] = $0 }
                    )
                  )
                  .textFieldStyle(.roundedBorder)
                  .frame(maxWidth: 130)
                  TextField(
                    "https://immich.example.ts.net or http://192.0.2.10:2283",
                    text: Binding(
                      get: { appendURLByDest[dest.id] ?? "" },
                      set: { appendURLByDest[dest.id] = $0 }
                    )
                  )
                  .textFieldStyle(.roundedBorder)
                  Button("Add Server URL") {
                    let lbl = appendLabelByDest[dest.id] ?? ""
                    let url = appendURLByDest[dest.id] ?? ""
                    vm.addImmichEndpoint(to: dest.id, label: lbl, serverURL: url)
                    appendLabelByDest[dest.id] = ""
                    appendURLByDest[dest.id] = ""
                  }
                }
                HStack(spacing: 6) {
                  SecureField(
                    "Update Immich API Key (Keychain)",
                    text: Binding(
                      get: { appendImmichAPIKeyByDest[dest.id] ?? "" },
                      set: { appendImmichAPIKeyByDest[dest.id] = $0 }
                    )
                  )
                  .textFieldStyle(.roundedBorder)
                  Button("Save API Key") {
                    let key = appendImmichAPIKeyByDest[dest.id] ?? ""
                    vm.saveImmichAPIKey(account: dest.keychainAccount, apiKey: key)
                    appendImmichAPIKeyByDest[dest.id] = ""
                  }
                }
                VStack(alignment: .leading, spacing: 4) {
                  HStack(spacing: 14) {
                    Toggle("Albums", isOn: $vm.multiConfig.destinations[idx].immichSyncAlbums)
                      .onChange(of: vm.multiConfig.destinations[idx].immichSyncAlbums) { _, _ in
                        vm.saveMultiConfig()
                      }
                    Toggle("Stacks", isOn: $vm.multiConfig.destinations[idx].immichSyncStacks)
                      .onChange(of: vm.multiConfig.destinations[idx].immichSyncStacks) { _, _ in
                        vm.saveMultiConfig()
                      }
                    Toggle("Tags", isOn: $vm.multiConfig.destinations[idx].immichSyncTags)
                      .onChange(of: vm.multiConfig.destinations[idx].immichSyncTags) { _, _ in
                        vm.saveMultiConfig()
                      }
                    Toggle(
                      "Apple People & Faces",
                      isOn: $vm.multiConfig.destinations[idx].immichSyncPeopleAndFaces
                    )
                    .onChange(of: vm.multiConfig.destinations[idx].immichSyncPeopleAndFaces) {
                      _, _ in vm.saveMultiConfig()
                    }
                  }
                  .font(.caption)

                  HStack(spacing: 12) {
                    Toggle(
                      "2-Way: Import New",
                      isOn: $vm.multiConfig.destinations[idx].immichTwoWayImportNewAssets
                    )
                    .onChange(of: vm.multiConfig.destinations[idx].immichTwoWayImportNewAssets) {
                      _, _ in vm.saveMultiConfig()
                    }
                    Toggle(
                      "2-Way: Favorites",
                      isOn: $vm.multiConfig.destinations[idx].immichTwoWayFavorites
                    )
                    .onChange(of: vm.multiConfig.destinations[idx].immichTwoWayFavorites) { _, _ in
                      vm.saveMultiConfig()
                    }
                    Toggle(
                      "2-Way: Albums",
                      isOn: $vm.multiConfig.destinations[idx].immichTwoWayAlbums
                    )
                    .onChange(of: vm.multiConfig.destinations[idx].immichTwoWayAlbums) { _, _ in
                      vm.saveMultiConfig()
                    }
                    Toggle(
                      "2-Way: Dates/GPS",
                      isOn: $vm.multiConfig.destinations[idx].immichTwoWayDatesAndLocations
                    )
                    .onChange(of: vm.multiConfig.destinations[idx].immichTwoWayDatesAndLocations) {
                      _, _ in vm.saveMultiConfig()
                    }
                  }
                  .font(.caption)
                }
              } else if dest.kind == .smbNAS {
                ForEach(dest.shareEndpoints) { ep in
                  HStack {
                    Text("• [\(ep.label)] \(ep.shareURL)")
                      .font(.caption2.monospaced())
                      .textSelection(.enabled)
                    Spacer()
                    Button(role: .destructive) {
                      vm.removeEndpoint(from: dest.id, endpointID: ep.id)
                    } label: {
                      Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                  }
                }
                HStack(spacing: 6) {
                  TextField(
                    "Label (e.g. Tailscale)",
                    text: Binding(
                      get: { appendLabelByDest[dest.id] ?? "" },
                      set: { appendLabelByDest[dest.id] = $0 }
                    )
                  )
                  .textFieldStyle(.roundedBorder)
                  .frame(maxWidth: 130)
                  TextField(
                    "nfs://host/export/path or smb://host/share",
                    text: Binding(
                      get: { appendURLByDest[dest.id] ?? "" },
                      set: { appendURLByDest[dest.id] = $0 }
                    )
                  )
                  .textFieldStyle(.roundedBorder)
                  Button("Add Failover") {
                    let lbl = appendLabelByDest[dest.id] ?? ""
                    let url = appendURLByDest[dest.id] ?? ""
                    vm.addEndpoint(to: dest.id, label: lbl, shareURL: url)
                    appendLabelByDest[dest.id] = ""
                    appendURLByDest[dest.id] = ""
                  }
                }
              }

              if let status = vm.destinationHealthResults[dest.id] {
                Text(status)
                  .font(.caption2)
                  .foregroundStyle(status.hasPrefix("OK") ? .green : .red)
              }
            }
            .padding(.vertical, 4)
          }
        }
      }

      Section("Add New Destination") {
        TextField("Display Name", text: $newName, prompt: Text("e.g. NAS Photos Archive"))
          .textFieldStyle(.roundedBorder)
        Picker("Kind", selection: $newKind) {
          ForEach(DestinationKind.allCases, id: \.self) { k in
            Text(k.displayName).tag(k)
          }
        }

        if newKind == .immich {
          VStack(alignment: .leading, spacing: 6) {
            Text(
              "Ordered Immich Server URLs (sticky failover — skips SMB/NFS completely; add LAN + Tailscale URLs)"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            ForEach(newDraftEndpoints) { ep in
              HStack {
                Text("[\(ep.label)] \(ep.shareURL)")
                  .font(.caption.monospaced())
                Spacer()
                Button(role: .destructive) {
                  newDraftEndpoints.removeAll { $0.id == ep.id }
                } label: {
                  Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
              }
            }
            HStack(spacing: 6) {
              TextField("Label (e.g. Home LAN)", text: $draftEndpointLabel)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 140)
              TextField(
                "http://192.0.2.10:2283 or https://immich.example.ts.net",
                text: $draftEndpointURL
              )
              .textFieldStyle(.roundedBorder)
              Button("Add URL") {
                let u = draftEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !u.isEmpty else { return }
                let lbl =
                  draftEndpointLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                  ? "Server \(newDraftEndpoints.count + 1)" : draftEndpointLabel
                newDraftEndpoints.append(NetworkShareEndpoint(label: lbl, shareURL: u))
                draftEndpointLabel = ""
                draftEndpointURL = ""
              }
            }
          }

          TextField("Device ID (for Immich dedup)", text: $immichDeviceID)
            .textFieldStyle(.roundedBorder)

          SecureField("Immich API Key (stored securely in Keychain)", text: $immichAPIKey)
            .textFieldStyle(.roundedBorder)

          Toggle("Sync Apple Photos Albums -> Immich Albums", isOn: $immichSyncAlbums)
          Toggle("Stack RAW+JPEG & Edited Versions", isOn: $immichSyncStacks)
          Toggle("Sync Photos.sqlite Keywords -> Immich Tags", isOn: $immichSyncTags)
          Toggle(
            "Match & Name Immich People/Faces from Apple Photos (Photos.sqlite + IoU)",
            isOn: $immichSyncPeopleAndFaces
          )
          Divider()
          Text("Opt-In Safe Two-Way Sync (Immich -> Apple Photos, non-destructive)")
            .font(.caption)
            .foregroundStyle(.secondary)
          Toggle(
            "Import new Immich uploads into Apple Photos", isOn: $immichTwoWayImportNewAssets)
          Toggle("Two-way sync Favorites", isOn: $immichTwoWayFavorites)
          Toggle("Two-way sync Album membership", isOn: $immichTwoWayAlbums)
          Toggle("Two-way sync Dates & GPS locations", isOn: $immichTwoWayDatesAndLocations)
        } else if newKind == .smbNAS {
          VStack(alignment: .leading, spacing: 6) {
            Text(
              "Failover Share Endpoints (sticky until disconnect; automatically mounts & fails over)"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            ForEach(newDraftEndpoints) { ep in
              HStack {
                Text("[\(ep.label)] \(ep.shareURL)")
                  .font(.caption.monospaced())
                Spacer()
                Button(role: .destructive) {
                  newDraftEndpoints.removeAll { $0.id == ep.id }
                } label: {
                  Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
              }
            }
            HStack(spacing: 6) {
              TextField("Label (e.g. LAN)", text: $draftEndpointLabel)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 130)
              TextField(
                "nfs://192.0.2.10/export/shared or smb://nas.local/photos",
                text: $draftEndpointURL
              )
              .textFieldStyle(.roundedBorder)
              Button("Add Endpoint") {
                let u = draftEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !u.isEmpty else { return }
                let lbl =
                  draftEndpointLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                  ? "Endpoint \(newDraftEndpoints.count + 1)" : draftEndpointLabel
                newDraftEndpoints.append(NetworkShareEndpoint(label: lbl, shareURL: u))
                draftEndpointLabel = ""
                draftEndpointURL = ""
              }
            }
          }

          TextField(
            "Archive Subpath inside Share (e.g. mac-relay-archive)",
            text: $newArchiveSubpath
          )
          .textFieldStyle(.roundedBorder)

          Toggle("Auto-mount & failover endpoints silently via NetFS", isOn: $newAutoMountEnabled)

          TextField(
            "Manual Root Path (optional fallback if not using share URLs)",
            text: $newPath,
            prompt: Text("/Volumes/PhotosArchive")
          )
          .textFieldStyle(.roundedBorder)

          Toggle(
            "Require network filesystem (block unmounted local stubs)",
            isOn: $requireNetworkMount)
        } else if newKind == .localVolume {
          TextField("Root Path", text: $newPath, prompt: Text("/Volumes/BackupDrive/Photos"))
            .textFieldStyle(.roundedBorder)
          HStack {
            TextField("Expected Volume UUID", text: $newVolumeUUID)
              .textFieldStyle(.roundedBorder)
            Button("Detect UUID") {
              if let detected = vm.detectVolumeUUID(forPath: newPath) {
                newVolumeUUID = detected
              }
            }
            .disabled(newPath.isEmpty)
          }
        } else if newKind == .s3Compatible {
          TextField(
            "Endpoint URL", text: $s3Endpoint,
            prompt: Text("https://s3.us-west-004.backblazeb2.com")
          )
          .textFieldStyle(.roundedBorder)
          TextField("Bucket", text: $s3Bucket)
            .textFieldStyle(.roundedBorder)
          HStack {
            TextField("Region", text: $s3Region).textFieldStyle(.roundedBorder)
            TextField("Prefix", text: $s3Prefix).textFieldStyle(.roundedBorder)
          }
          TextField("Access Key ID (saved to Keychain)", text: $s3AccessKey)
            .textFieldStyle(.roundedBorder)
          SecureField("Secret Access Key (saved to Keychain)", text: $s3SecretKey)
            .textFieldStyle(.roundedBorder)
        } else if newKind == .restic {
          TextField(
            "Restic Repository", text: $resticRepo,
            prompt: Text("s3:https://... or /Volumes/Backup/restic")
          )
          .textFieldStyle(.roundedBorder)
          SecureField("Restic Password (saved to Keychain)", text: $resticPassword)
            .textFieldStyle(.roundedBorder)
        }

        Button("Add Destination") {
          let trimmedName = newName.trimmingCharacters(in: .whitespacesAndNewlines)
          guard !trimmedName.isEmpty else { return }
          var finalEndpoints = newDraftEndpoints
          let leftoverURL = draftEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
          if !leftoverURL.isEmpty {
            let lbl =
              draftEndpointLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              ? "Endpoint \(finalEndpoints.count + 1)" : draftEndpointLabel
            finalEndpoints.append(NetworkShareEndpoint(label: lbl, shareURL: leftoverURL))
          }
          let id = UUID().uuidString.lowercased()
          let cfg = DestinationConfig(
            id: id,
            name: trimmedName,
            kind: newKind,
            enabled: true,
            rootPath: newPath.trimmingCharacters(in: .whitespacesAndNewlines),
            shareEndpoints: newKind == .smbNAS ? finalEndpoints : [],
            archiveSubpath: newArchiveSubpath.trimmingCharacters(in: .whitespacesAndNewlines),
            autoMountEnabled: newAutoMountEnabled,
            expectedVolumeUUID: newVolumeUUID.isEmpty ? nil : newVolumeUUID,
            requireNetworkFilesystem: newKind == .smbNAS ? requireNetworkMount : false,
            immichEndpoints: newKind == .immich ? finalEndpoints : [],
            immichDeviceID: immichDeviceID,
            immichSyncAlbums: immichSyncAlbums,
            immichSyncStacks: immichSyncStacks,
            immichSyncTags: immichSyncTags,
            immichSyncPeopleAndFaces: immichSyncPeopleAndFaces,
            immichTwoWayImportNewAssets: immichTwoWayImportNewAssets,
            immichTwoWayFavorites: immichTwoWayFavorites,
            immichTwoWayAlbums: immichTwoWayAlbums,
            immichTwoWayDatesAndLocations: immichTwoWayDatesAndLocations,
            s3Endpoint: s3Endpoint,
            s3Bucket: s3Bucket,
            s3Region: s3Region,
            s3Prefix: s3Prefix,
            resticRepo: resticRepo,
            keychainAccount: id
          )
          if newKind == .immich && !immichAPIKey.isEmpty {
            vm.saveImmichAPIKey(account: id, apiKey: immichAPIKey)
          } else if newKind == .s3Compatible && !s3AccessKey.isEmpty {
            vm.saveS3Credentials(account: id, accessKeyID: s3AccessKey, secretKey: s3SecretKey)
          } else if newKind == .restic && !resticPassword.isEmpty {
            vm.saveResticPassword(account: id, password: resticPassword)
          }
          vm.multiConfig.destinations.append(cfg)
          if vm.multiConfig.photos.primaryDestinationID == nil || newKind == .immich {
            vm.multiConfig.photos.primaryDestinationID = cfg.id
          }
          vm.saveMultiConfig()
          newName = ""
          newPath = ""
          newDraftEndpoints = []
          draftEndpointLabel = ""
          draftEndpointURL = ""
          newVolumeUUID = ""
          immichAPIKey = ""
          s3AccessKey = ""
          s3SecretKey = ""
          resticPassword = ""
        }
        .buttonStyle(.borderedProminent)
        .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }
    .formStyle(.grouped)
  }

  private func destinationSubtitle(_ dest: DestinationConfig) -> String {
    switch dest.kind {
    case .immich:
      return
        "\(dest.immichEndpoints.count) server URL(s) • faces=\(dest.immichSyncPeopleAndFaces) • albums=\(dest.immichSyncAlbums) • 2way=\(ImmichTwoWaySyncOptions(from: dest).anyEnabled)"
    case .smbNAS:
      if !dest.shareEndpoints.isEmpty {
        let sub = dest.archiveSubpath.isEmpty ? "(share root)" : dest.archiveSubpath
        return
          "\(dest.shareEndpoints.count) endpoint(s) • subpath=\(sub) • autoMount=\(dest.autoMountEnabled)"
      }
      return "\(dest.rootPath) (networkGuard=\(dest.requireNetworkFilesystem))"
    case .localVolume:
      return "\(dest.rootPath) (UUID=\(dest.expectedVolumeUUID ?? "unset"))"
    case .s3Compatible:
      return "\(dest.s3Endpoint)/\(dest.s3Bucket)/\(dest.s3Prefix)"
    case .restic:
      return dest.resticRepo
    }
  }
}

// MARK: - Additional Sources View

private struct AdditionalSourcesView: View {
  @ObservedObject var vm: RelayViewModel

  var body: some View {
    Form {
      Section("Voice Memos -> Archive") {
        Toggle(
          "Enable Voice Memos backup", isOn: $vm.multiConfig.additionalSources.voiceMemosEnabled
        )
        .onChange(of: vm.multiConfig.additionalSources.voiceMemosEnabled) { _, _ in
          vm.saveMultiConfig()
        }
        TextField("Recordings Path", text: $vm.multiConfig.additionalSources.voiceMemosSourcePath)
          .textFieldStyle(.roundedBorder)
        destinationPicker(
          "Destination",
          selection: Binding(
            get: { vm.multiConfig.additionalSources.voiceMemosDestinationID ?? "" },
            set: {
              vm.multiConfig.additionalSources.voiceMemosDestinationID = $0.isEmpty ? nil : $0
              vm.saveMultiConfig()
            }
          )
        )
      }

      Section("Apple Notes -> Markdown Archive (Read-Only)") {
        Toggle("Enable Apple Notes archival", isOn: $vm.multiConfig.additionalSources.notesEnabled)
          .onChange(of: vm.multiConfig.additionalSources.notesEnabled) { _, _ in
            vm.saveMultiConfig()
          }
        TextField(
          "NoteStore.sqlite Path", text: $vm.multiConfig.additionalSources.notesDatabasePath
        )
        .textFieldStyle(.roundedBorder)
        destinationPicker(
          "Destination",
          selection: Binding(
            get: { vm.multiConfig.additionalSources.notesDestinationID ?? "" },
            set: {
              vm.multiConfig.additionalSources.notesDestinationID = $0.isEmpty ? nil : $0
              vm.saveMultiConfig()
            }
          )
        )
      }

      Section("Apple Contacts -> Periodic vCard + JSON Snapshot") {
        Toggle(
          "Enable periodic Contacts snapshots",
          isOn: $vm.multiConfig.additionalSources.contactsSnapshotEnabled
        )
        .onChange(of: vm.multiConfig.additionalSources.contactsSnapshotEnabled) { _, _ in
          vm.saveMultiConfig()
        }
        destinationPicker(
          "Destination",
          selection: Binding(
            get: { vm.multiConfig.additionalSources.contactsSnapshotDestinationID ?? "" },
            set: {
              vm.multiConfig.additionalSources.contactsSnapshotDestinationID = $0.isEmpty ? nil : $0
              vm.saveMultiConfig()
            }
          )
        )
      }

      Section("Run Additional Sources") {
        HStack {
          Button("Sync Enabled Sources Now") { vm.runAdditionalSourcesNow() }
            .buttonStyle(.borderedProminent)
            .disabled(vm.isRunningAdditionalSources)
          if vm.isRunningAdditionalSources {
            ProgressView().controlSize(.small)
          }
        }
        if let res = vm.additionalSourcesResult {
          Text(res).font(.caption).foregroundStyle(.secondary)
        }
      }
    }
    .formStyle(.grouped)
  }

  private func destinationPicker(_ title: String, selection: Binding<String>) -> some View {
    Picker(title, selection: selection) {
      Text("(None)").tag("")
      ForEach(vm.multiConfig.destinations) { d in
        Text("\(d.name) [\(d.kind.displayName)]").tag(d.id)
      }
    }
  }
}

// MARK: - Unified Activity & Reports

private struct ActivityAndReportsView: View {
  @ObservedObject var vm: RelayViewModel

  var body: some View {
    Form {
      Section("Quick File Actions") {
        HStack {
          Button("Reveal Messages Config") { vm.openConfigFile() }
          Button("Reveal Multi-Relay Config") { vm.openMultiConfigFile() }
          Button("Open Logs Folder") { vm.openLogsFolder() }
          Button("Open State Folder") { vm.openStateFolder() }
        }
      }

      Section("Unified Multi-Pipeline Activity") {
        if vm.unifiedEvents.isEmpty {
          Text("No activity logged in this session yet.")
            .foregroundStyle(.secondary)
        } else {
          List(vm.unifiedEvents.prefix(150)) { ev in
            HStack(alignment: .top, spacing: 8) {
              Text(ev.timestamp, style: .time)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
              Text("[\(ev.pipelineID)]")
                .font(.caption2.bold())
                .foregroundStyle(.secondary)
              Text(ev.summary)
                .font(.caption)
                .foregroundStyle(
                  ev.level == .error ? .red : (ev.level == .warning ? .orange : .primary))
            }
          }
          .frame(minHeight: 320)
        }
      }
    }
    .formStyle(.grouped)
  }
}

// MARK: - Existing Messages Tabs (100% Intact)

private struct AccountTabView: View {
  @ObservedObject var vm: RelayViewModel

  var body: some View {
    Form {
      Section("Google OAuth Setup") {
        Picker("Account Type", selection: $vm.config.accountType) {
          ForEach(GoogleAccountType.allCases, id: \.self) { type in
            Text(type.displayName).tag(type)
          }
        }
        .onChange(of: vm.config.accountType) { _, _ in vm.saveConfig() }

        TextField(
          "OAuth Client ID", text: $vm.config.oauthClientID,
          prompt: Text("xxxx.apps.googleusercontent.com")
        )
        .textFieldStyle(.roundedBorder)
        .onSubmit { vm.saveConfig() }

        HStack {
          SecureField(
            vm.hasStoredClientSecret
              ? "Client Secret saved in Keychain (enter to replace)"
              : "OAuth Client Secret (optional for Desktop PKCE)",
            text: $vm.clientSecretInput
          )
          .textFieldStyle(.roundedBorder)
          Button("Save Secret") { vm.saveClientSecret() }
            .disabled(vm.clientSecretInput.isEmpty)
        }

        Text(
          vm.config.accountType == .workspace
            ? "Google Workspace: set OAuth Consent Screen to Internal in Google Cloud Console. Refresh tokens persist indefinitely."
            : "Personal Gmail: set OAuth Consent Screen Publishing Status to Production to avoid 7-day refresh token expiration."
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }

      Section("Setup Checklist") {
        HStack {
          Image(
            systemName: vm.fullDiskAccessGranted
              ? "checkmark.circle.fill" : "exclamationmark.circle.fill"
          )
          .foregroundStyle(vm.fullDiskAccessGranted ? .green : .orange)
          Text(
            vm.fullDiskAccessGranted
              ? "1. Full Disk Access: Granted" : "1. Full Disk Access: Required to read Messages"
          )
          Spacer()
          if !vm.fullDiskAccessGranted {
            Button("Open Settings") { vm.openFullDiskAccessSettings() }
          }
        }

        HStack {
          Image(
            systemName: vm.contactsAuthorized
              ? "checkmark.circle.fill" : "exclamationmark.circle.fill"
          )
          .foregroundStyle(vm.contactsAuthorized ? .green : .orange)
          Text(
            vm.contactsAuthorized
              ? "2. Apple Contacts: Authorized (\(vm.indexedContactHandles) handles indexed)"
              : "2. Apple Contacts: Not authorized (names won't resolve)"
          )
          Spacer()
          if !vm.contactsAuthorized {
            Button("Grant Access") { vm.requestContactsPermission() }
            Button("Open Settings") { vm.openContactsSettings() }
          }
        }

        HStack {
          Image(
            systemName: vm.isSignedIn ? "checkmark.circle.fill" : "exclamationmark.circle.fill"
          )
          .foregroundStyle(vm.isSignedIn ? .green : .orange)
          Text(
            vm.isSignedIn
              ? "3. Google Account: Connected (\(vm.config.userEmail))"
              : "3. Google Account: Not signed in"
          )
          Spacer()
          if vm.isSignedIn {
            Button("Sign Out", role: .destructive) { vm.signOut() }
          }
          Button(vm.isSignedIn ? "Re-authenticate" : "Sign in with Google") {
            vm.signInWithGoogle()
          }
          .buttonStyle(.borderedProminent)
          .disabled(vm.isAuthenticating)
        }

        HStack {
          Image(systemName: vm.smokeTestResult != nil ? "checkmark.circle.fill" : "play.circle")
            .foregroundStyle(vm.smokeTestResult != nil ? .green : .secondary)
          Text("4. Live End-to-End Verification (Gmail + Threading + People API)")
          Spacer()
          if vm.isRunningSmokeTest {
            ProgressView().controlSize(.small)
          }
          Button("Run Smoke Test") { vm.runLiveSmokeTest() }
            .disabled(!vm.isSignedIn || vm.isRunningSmokeTest)
        }
        if let result = vm.smokeTestResult {
          Text(result)
            .font(.caption)
            .foregroundStyle(.green)
        }
      }

      Section("My Identity (for AI Context)") {
        TextField(
          "My Display Name", text: $vm.config.myDisplayName, prompt: Text("e.g. Alex Rivera")
        )
        .textFieldStyle(.roundedBorder)
        .onChange(of: vm.config.myDisplayName) { _, _ in vm.saveConfig() }

        TextField(
          "My Phone Numbers / Aliases (comma-separated)",
          text: Binding(
            get: { vm.config.myHandles.joined(separator: ", ") },
            set: { newValue in
              vm.config.myHandles =
                newValue
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
              vm.saveConfig()
            }
          ),
          prompt: Text("+15550100100")
        )
        .textFieldStyle(.roundedBorder)

        Text(
          "Any messages or participants matching these handles (plus your Apple Contact card matching \(vm.config.userEmail.isEmpty ? "your email" : vm.config.userEmail)) are attributed directly to Me <\(vm.config.userEmail.isEmpty ? "your email" : vm.config.userEmail)> instead of @imessage.local."
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }

      if let stats = vm.stats {
        Section("Relay Summary") {
          LabeledContent("Messages Relayed", value: "\(stats.totalRelayedMessages)")
          LabeledContent("Tracked Gmail Threads", value: "\(stats.trackedThreads)")
          LabeledContent("Enriched Contacts", value: "\(stats.syncedContacts)")
          LabeledContent("Last Chat DB ROWID", value: "\(stats.lastRowID)")
        }
      }
    }
    .formStyle(.grouped)
  }
}

private struct GmailThreadingTabView: View {
  @ObservedObject var vm: RelayViewModel

  var body: some View {
    Form {
      Section("Labels & Inbox Behavior") {
        TextField("Root Gmail Label", text: $vm.config.rootLabel)
          .textFieldStyle(.roundedBorder)
          .onChange(of: vm.config.rootLabel) { _, _ in vm.saveConfig() }

        Toggle(
          "Add sub-labels (e.g. \(vm.config.rootLabel)/Group, \(vm.config.rootLabel)/SMS)",
          isOn: $vm.config.addServiceSublabels
        )
        .onChange(of: vm.config.addServiceSublabels) { _, _ in vm.saveConfig() }

        Toggle("Skip Inbox (archive immediately under label)", isOn: $vm.config.skipInbox)
          .onChange(of: vm.config.skipInbox) { _, _ in vm.saveConfig() }

        Toggle("Mark relayed messages as read", isOn: $vm.config.markAsRead)
          .onChange(of: vm.config.markAsRead) { _, _ in vm.saveConfig() }
      }

      Section("Natural Email Threading & Rollover") {
        VStack(alignment: .leading, spacing: 4) {
          HStack {
            Text("Same-Sender Burst Batch Window")
            Spacer()
            Text(
              vm.config.sameSenderBatchWindowSeconds == 0
                ? "Off (1 email per text)" : "\(vm.config.sameSenderBatchWindowSeconds)s"
            )
            .foregroundStyle(.secondary)
          }
          Slider(
            value: Binding(
              get: { Double(vm.config.sameSenderBatchWindowSeconds) },
              set: {
                vm.config.sameSenderBatchWindowSeconds = Int($0)
                vm.saveConfig()
              }
            ),
            in: 0...180,
            step: 15
          )
          Text(
            "Batches consecutive texts from the same person; flushes immediately when the other person replies so exchanges read like normal email."
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }

        Stepper(
          "Roll over thread after \(vm.config.threadRolloverLimit) emails (Gmail cap is 100)",
          value: $vm.config.threadRolloverLimit,
          in: 20...98,
          step: 5
        )
        .onChange(of: vm.config.threadRolloverLimit) { _, _ in vm.saveConfig() }

        Stepper(
          "Include last \(vm.config.rolloverRecapMessageCount) messages in rollover continuation header",
          value: $vm.config.rolloverRecapMessageCount,
          in: 3...25
        )
        .onChange(of: vm.config.rolloverRecapMessageCount) { _, _ in vm.saveConfig() }
      }
    }
    .formStyle(.grouped)
  }
}

private struct FiltersTabView: View {
  @ObservedObject var vm: RelayViewModel
  @State private var newHandle = ""
  @State private var newKeyword = ""

  var body: some View {
    Form {
      Section("Filter Mode & Noise Reduction") {
        Picker("Mode", selection: $vm.config.filterMode) {
          ForEach(RelayFilterMode.allCases, id: \.self) { mode in
            Text(mode.displayName).tag(mode)
          }
        }
        .onChange(of: vm.config.filterMode) { _, _ in vm.saveConfig() }

        Toggle(
          "Exclude 2FA / OTP verification codes & short-code senders",
          isOn: $vm.config.excludeOTPAndShortCodes
        )
        .onChange(of: vm.config.excludeOTPAndShortCodes) { _, _ in vm.saveConfig() }

        Toggle("Relay Tapback reactions (Loved, Liked, etc.)", isOn: $vm.config.relayTapbacks)
          .onChange(of: vm.config.relayTapbacks) { _, _ in vm.saveConfig() }

        Toggle("Relay message edits & unsends", isOn: $vm.config.relayEditsAndUnsends)
          .onChange(of: vm.config.relayEditsAndUnsends) { _, _ in vm.saveConfig() }
      }

      Section(
        vm.config.filterMode == .denylist
          ? "Excluded Senders / Handles" : "Allowed Senders / Handles"
      ) {
        HStack {
          TextField("Phone number (+15551234567) or email", text: $newHandle)
            .textFieldStyle(.roundedBorder)
          Button("Add") {
            let trimmed = newHandle.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            if vm.config.filterMode == .denylist {
              vm.config.excludedHandles.append(trimmed)
            } else {
              vm.config.includedHandles.append(trimmed)
            }
            newHandle = ""
            vm.saveConfig()
          }
        }

        let handleList =
          vm.config.filterMode == .denylist
          ? vm.config.excludedHandles : vm.config.includedHandles
        ForEach(Array(handleList.enumerated()), id: \.offset) { idx, item in
          HStack {
            Text(item)
            Spacer()
            Button(role: .destructive) {
              if vm.config.filterMode == .denylist {
                vm.config.excludedHandles.remove(at: idx)
              } else {
                vm.config.includedHandles.remove(at: idx)
              }
              vm.saveConfig()
            } label: {
              Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
          }
        }

        if !vm.recentChats.isEmpty {
          Menu("Quick-add from recent chats…") {
            ForEach(vm.recentChats.prefix(20), id: \.id) { chat in
              Button("\(chat.name) (\(chat.identifier))") {
                if vm.config.filterMode == .denylist {
                  if !vm.config.excludedChatIdentifiers.contains(chat.identifier) {
                    vm.config.excludedChatIdentifiers.append(chat.identifier)
                  }
                } else {
                  if !vm.config.includedChatIdentifiers.contains(chat.identifier) {
                    vm.config.includedChatIdentifiers.append(chat.identifier)
                  }
                }
                vm.saveConfig()
              }
            }
          }
        }
      }

      Section("Excluded Keywords or /regex/") {
        HStack {
          TextField("Keyword or /pattern/", text: $newKeyword)
            .textFieldStyle(.roundedBorder)
          Button("Add") {
            let trimmed = newKeyword.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            vm.config.excludedKeywords.append(trimmed)
            newKeyword = ""
            vm.saveConfig()
          }
        }
        ForEach(Array(vm.config.excludedKeywords.enumerated()), id: \.offset) { idx, kw in
          HStack {
            Text(kw)
            Spacer()
            Button(role: .destructive) {
              vm.config.excludedKeywords.remove(at: idx)
              vm.saveConfig()
            } label: {
              Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
          }
        }
      }
    }
    .formStyle(.grouped)
  }
}

private struct AttachmentsTabView: View {
  @ObservedObject var vm: RelayViewModel

  var body: some View {
    Form {
      Section("Media & Files") {
        Toggle("Relay images", isOn: $vm.config.relayImages)
          .onChange(of: vm.config.relayImages) { _, _ in vm.saveConfig() }

        Toggle(
          "Convert HEIC / HEIF photos to JPEG for Gmail inline previews",
          isOn: $vm.config.convertHeicToJpeg
        )
        .disabled(!vm.config.relayImages)
        .onChange(of: vm.config.convertHeicToJpeg) { _, _ in vm.saveConfig() }

        Toggle(
          "Relay other attachments (PDFs, videos, audio, documents)",
          isOn: $vm.config.relayOtherAttachments
        )
        .onChange(of: vm.config.relayOtherAttachments) { _, _ in vm.saveConfig() }

        Stepper(
          "Max attachment size: \(vm.config.maxAttachmentSizeMB) MB (Gmail limit is 25 MB)",
          value: $vm.config.maxAttachmentSizeMB,
          in: 1...24
        )
        .onChange(of: vm.config.maxAttachmentSizeMB) { _, _ in vm.saveConfig() }

        Text(
          "Omitted or oversized attachments leave a clear inline note in the email body so AI agents still know a file was shared."
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }
    }
    .formStyle(.grouped)
  }
}

private struct ContactsSyncTabView: View {
  @ObservedObject var vm: RelayViewModel

  var body: some View {
    Form {
      Section("Contact Enrichment Sync (Apple / iCloud Contacts ↔ Google Contacts)") {
        Toggle(
          "Enable periodic contact enrichment sync", isOn: $vm.config.enableContactEnrichmentSync
        )
        .onChange(of: vm.config.enableContactEnrichmentSync) { _, _ in vm.saveConfig() }

        Toggle(
          "Two-way sync (also enrich Apple / iCloud Contacts from Google Contacts)",
          isOn: $vm.config.enableTwoWayContactSync
        )
        .onChange(of: vm.config.enableTwoWayContactSync) { _, _ in vm.saveConfig() }

        Toggle(
          "Update existing contacts only (never create new contacts)",
          isOn: $vm.config.updateExistingContactsOnly
        )
        .onChange(of: vm.config.updateExistingContactsOnly) { _, _ in vm.saveConfig() }

        Toggle(
          "Bridge phone-only Google Contacts with <phone>@imessage.local alias",
          isOn: $vm.config.bridgePhoneOnlyContactsWithAlias
        )
        .onChange(of: vm.config.bridgePhoneOnlyContactsWithAlias) { _, _ in vm.saveConfig() }

        TextField(
          "Google Contact Group for newly created contacts", text: $vm.config.contactGroupLabel
        )
        .textFieldStyle(.roundedBorder)
        .onChange(of: vm.config.contactGroupLabel) { _, _ in vm.saveConfig() }

        Stepper(
          "Sync interval: every \(vm.config.contactSyncIntervalMinutes) minutes",
          value: $vm.config.contactSyncIntervalMinutes,
          in: 15...1440,
          step: 15
        )
        .onChange(of: vm.config.contactSyncIntervalMinutes) { _, _ in vm.saveConfig() }

        Text(
          "Only inspects handles seen in your iMessage chats. If a contact already exists in Google (matched by phone or email), it appends missing values without overwriting existing fields or creating duplicates."
        )
        .font(.caption)
        .foregroundStyle(.secondary)

        HStack {
          Button("Preview Changes (Dry Run)") {
            vm.runContactsSync(dryRun: true)
          }
          .disabled(vm.isSyncingContacts || !vm.isSignedIn)

          Button("Sync Now") {
            vm.runContactsSync(dryRun: false)
          }
          .buttonStyle(.borderedProminent)
          .disabled(vm.isSyncingContacts || !vm.isSignedIn)

          if vm.isSyncingContacts {
            ProgressView().controlSize(.small)
          }
        }
      }

      if let report = vm.contactSyncPreview {
        Section(report.dryRun ? "Dry-Run Preview" : "Last Sync Result") {
          Text(
            "Appended: \(report.appendedCount)  •  Created: \(report.createdCount)  •  Skipped: \(report.skippedCount)"
          )
          .fontWeight(.medium)
          let visible = report.actions.filter {
            if case .skip = $0 { return false }
            return true
          }
          if visible.isEmpty {
            if !vm.contactsAuthorized {
              Text(
                "Apple Contacts access is not authorized yet — grant Contacts access in Overview or Account tab so names can be resolved."
              )
              .foregroundStyle(.orange)
            } else {
              Text("All named iMessage contacts are already up to date in Google Contacts.")
                .foregroundStyle(.secondary)
            }
          } else {
            ForEach(visible.prefix(30)) { item in
              Text("• \(item.summary)").font(.caption)
            }
          }
        }
      }
    }
    .formStyle(.grouped)
  }
}

private struct OperationsTabView: View {
  @ObservedObject var vm: RelayViewModel

  var body: some View {
    Form {
      Section("Service Controls") {
        Toggle(
          "Dry-Run Mode (evaluate filters & log without importing to Gmail)",
          isOn: $vm.config.dryRun
        )
        .onChange(of: vm.config.dryRun) { _, _ in vm.saveConfig() }

        Toggle(
          "Launch at Login (macOS LaunchAgent)",
          isOn: Binding(
            get: { vm.launchAgentInstalled },
            set: { vm.setLaunchAtLogin($0) }
          )
        )

        HStack {
          Button(vm.isRelayRunning ? (vm.isPaused ? "Resume Relay" : "Pause Relay") : "Start Relay")
          {
            vm.togglePause()
          }
          .buttonStyle(.borderedProminent)
          .disabled(!vm.isSignedIn)

          if vm.isRelayRunning {
            Button("Stop") {
              Task { await vm.stopRelay() }
            }
          }
          Spacer()
          Button("Open Logs Folder") {
            vm.openLogsFolder()
          }
        }
      }

      Section("Historical Backfill") {
        HStack {
          DatePicker(
            "Backfill messages since:", selection: $vm.backfillSinceDate, displayedComponents: .date
          )
          if vm.isBackfilling {
            Button("Cancel", role: .destructive) {
              vm.cancelBackfill()
            }
            ProgressView().controlSize(.small)
          } else {
            Button("Run Backfill") {
              vm.runBackfill()
            }
            .disabled(!vm.isSignedIn)
          }
        }
        Text(
          "Interrupted backfills (sleep, reboot, or app restart) automatically resume on launch unless 2+ consecutive crashes occur."
        )
        .font(.caption)
        .foregroundStyle(.secondary)
        if let prog = vm.backfillProgress {
          Text(
            "Scanned: \(prog.scannedMessages) • Relayed: \(prog.relayedEmails) • Skipped: \(prog.skippedMessages) (\(prog.currentChatName))"
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }
      }

      Section("Recent Messages Activity") {
        if vm.activityLog.isEmpty {
          Text("No relay activity yet.").foregroundStyle(.secondary)
        } else {
          List(vm.activityLog.prefix(50)) { event in
            HStack(alignment: .top, spacing: 8) {
              Text(event.timestamp, style: .time)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
              Text(event.summary)
                .font(.caption)
                .foregroundStyle(
                  event.level == .error ? .red : (event.level == .warning ? .orange : .primary))
            }
          }
          .frame(minHeight: 140)
        }
      }
    }
    .formStyle(.grouped)
  }
}
