import AdditionalSourcesCore
import IMsgCore
import IMsgRelayCore
import PhotosRelayCore
import RelayCore
import RelayReadModel
import SwiftUI

enum RelayEditor: String, Hashable {
  case messagesGmail = "Google accounts"
  case photosArchive = "Apple Photos"
  case destinations = "Storage"
  case additionalSources = "Mac backups"
  case localMCP = "Local MCP"
  case cloudBridge = "Cloud Bridge"
  case archiveFlows = "Archive flows"
  case source = "Source permissions"
}

struct EditorTarget: Hashable {
  let section: RelayEditor
  let id: String?
  init(_ section: RelayEditor, _ id: String? = nil) {
    self.section = section
    self.id = id
  }
}

private enum SidebarSection: String, CaseIterable, Identifiable {
  case overview = "Overview"
  case connections = "Connections"
  case flows = "Flows"
  case activityReports = "Activity & Reports"
  case readme = "README & Guide"

  var id: Self { self }
  var icon: String {
    switch self {
    case .overview: "gauge.with.dots.needle.33percent"
    case .connections: "point.3.connected.trianglepath.dotted"
    case .flows: "arrow.triangle.branch"
    case .activityReports: "doc.text.magnifyingglass"
    case .readme: "book.pages"
    }
  }
}

struct SettingsView: View {
  @ObservedObject var vm: RelayViewModel
  @ObservedObject var mcpVM: RelayMCPViewModel
  @ObservedObject var updater: AppUpdaterModel
  @State private var selection: SidebarSection? = .overview
  @State private var path: [EditorTarget] = []
  @State private var connectionSearch = ""
  @State private var flowSearch = ""
  @State private var connectionScope = HubScope.all
  @State private var flowScope = HubScope.all

  @ViewBuilder
  private func editor(_ target: EditorTarget) -> some View {
    switch target.section {
    case .source:
      if let id = target.id, let source = MCPSource(rawValue: id) {
        SourceSettings(source: source, vm: vm, mcpVM: mcpVM)
      }
    case .messagesGmail:
      if let id = target.id, id != "primary" {
        GoogleAccountsView(vm: vm, focusedID: id)
      } else {
        MessagesRelaySectionView(primary: target.id == "primary", vm: vm)
      }
    case .photosArchive:
      PhotosArchiveView(vm: vm)
    case .destinations:
      DestinationsManagerView(vm: vm, focusedID: target.id)
    case .additionalSources:
      AdditionalSourcesView(vm: vm)
    case .localMCP:
      LocalMCPView(vm: vm, mcpVM: mcpVM, focusedID: target.id)
    case .cloudBridge:
      if let id = target.id {
        GrantDetail(mcpVM: mcpVM, id: id) { path.append(EditorTarget(.cloudBridge)) }
      } else {
        CloudBridgeView(vm: vm, mcpVM: mcpVM)
      }
    case .archiveFlows:
      ArchiveFlowEditor(vm: vm)
    }
  }

  var body: some View {
    NavigationSplitView {
      VStack(spacing: 0) {
        List(
          SidebarSection.allCases,
          selection: Binding(
            get: { selection },
            set: {
              selection = $0
              path.removeAll()
            }
          )
        ) { section in
          Label(section.rawValue, systemImage: section.icon)
            .tag(section)
        }

        Divider()

        VStack(alignment: .leading, spacing: 8) {
          HStack {
            Text("Mac Relay \(updater.currentVersionLabel)")
              .font(.caption2.monospaced())
              .foregroundStyle(.secondary)
            Spacer()
          }

          Button {
            updater.checkForUpdates()
          } label: {
            Label("Check for Updates", systemImage: "arrow.triangle.2.circlepath")
              .frame(maxWidth: .infinity)
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
          .disabled(!updater.canCheckForUpdates)

          Toggle(
            "Auto-update",
            isOn: Binding(
              get: { updater.automaticallyChecksForUpdates },
              set: { updater.setAutomaticUpdatesEnabled($0) }
            )
          )
          .toggleStyle(.switch)
          .controlSize(.mini)
          .font(.caption)
        }
        .padding(12)
      }
      .navigationSplitViewColumnWidth(min: 190, ideal: 215, max: 250)
    } detail: {
      VStack(spacing: 0) {
        NavigationStack(path: $path) {
          Group {
            switch selection ?? .overview {
            case .overview:
              OverviewDashboardView(vm: vm) { editor in
                selection = .connections
                path = [EditorTarget(editor)]
              }
            case .connections, .flows:
              let flows = selection == .flows
              // Keep the list's ideal height from expanding the whole split view.
              GeometryReader { size in
                ConnectionHub(
                  vm: vm, mcpVM: mcpVM, flows: flows,
                  query: flows ? $flowSearch : $connectionSearch,
                  scope: flows ? $flowScope : $connectionScope,
                  open: { path.append($0) }
                )
                .frame(width: size.size.width, height: size.size.height)
                .id(selection)
              }
            case .activityReports:
              ActivityAndReportsView(vm: vm)
            case .readme:
              ReadmeGuideView(vm: vm)
            }
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .navigationTitle((selection ?? .overview).rawValue)
          .navigationDestination(for: EditorTarget.self) { target in
            editor(target).navigationTitle(target.section.rawValue)
          }
        }
        errorFooter
      }
    }
    .frame(minWidth: 920, minHeight: 420)
    .sheet(isPresented: $mcpVM.shouldShowOnboarding) {
      OnboardingWizardView(vm: vm, mcpVM: mcpVM)
    }
    .sheet(item: $mcpVM.pendingDeepLinkActivation) { pending in
      CloudDeepLinkConfirmSheet(pending: pending, mcpVM: mcpVM)
    }
  }

  @ViewBuilder private var errorFooter: some View {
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
        } else if err.localizedCaseInsensitiveContains("local network") {
          Button("Check LAN") {
            vm.requestLocalNetworkPermission()
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
          Button("Open LAN Settings") {
            vm.openLocalNetworkSettings()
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
  let edit: (RelayEditor) -> Void
  @State private var showThrottleSheet = false

  var body: some View {
    RelayPageContainer {
      RelayPageHeader(
        title: "Overview",
        subtitle:
          "Manage accounts in Connections. Open Flows to see who can read your data and where copies go."
      ) {
        if let last = vm.lastHealthCheckAt {
          RelayPill(
            text: "Checked \(last.formatted(.relative(presentation: .named)))",
            tint: .green,
            systemImage: "heart.fill"
          )
        }
      }

      if let mig = vm.migrationReport, mig.legacyConfigDetected || mig.legacyStateDBDetected {
        RelayCard(
          title: "Legacy Continuity Preserved",
          subtitle: "Migrated seamlessly from com.imsg-relay.app -> com.mac-relay.app",
          systemImage: "checkmark.shield.fill",
          tint: .green
        ) {
          Text(
            "Using your existing Messages state database (\(vm.multiConfig.legacyStateDatabasePath)) and Keychain OAuth credentials with zero message loss."
          )
          .font(.callout)
          .foregroundStyle(.secondary)
        }
      }

      RelayCard(
        title: "macOS Privacy & Permissions (com.mac-relay.app)",
        subtitle: "Health check runs automatically on activation and every 30 seconds.",
        systemImage: "hand.raised.fill",
        tint: .blue
      ) {
        VStack(spacing: 10) {
          PermissionRow(
            granted: vm.fullDiskAccessGranted,
            title: vm.fullDiskAccessGranted
              ? "Full Disk Access: Granted"
              : "Full Disk Access: Required for Messages (chat.db), Photos.sqlite, & Notes",
            secondaryLabel: vm.fullDiskAccessGranted ? nil : "Reveal App",
            secondaryAction: { vm.revealAppInFinder() },
            actionLabel: "Open Settings",
            action: { vm.openFullDiskAccessSettings() }
          )
          Divider()
          PermissionRow(
            granted: vm.contactsAuthorized,
            title:
              vm.contactsAuthorized
              ? "Apple Contacts: Authorized (\(vm.indexedContactHandles) handles indexed)"
              : "Apple Contacts: Permission required for contact names & snapshots",
            secondaryLabel: vm.contactsAuthorized ? nil : "Prompt Access",
            secondaryAction: { vm.requestContactsPermission() },
            actionLabel: "Open Settings",
            action: { vm.openContactsSettings() }
          )
          Divider()
          PermissionRow(
            granted: vm.photosAuthorization.canReadAssets,
            title: vm.photosAuthorization.canReadAssets
              ? "Apple Photos: Authorized (\(vm.photosAuthorization.rawValue))"
              : (vm.photosAuthorization == .notDetermined
                ? "Apple Photos: Click Prompt Access to register Mac Relay in System Settings"
                : "Apple Photos: \(vm.photosAuthorization.rawValue) — enable in System Settings -> Photos"),
            secondaryLabel: vm.photosAuthorization.canReadAssets ? nil : "Prompt Access",
            secondaryAction: { vm.requestPhotosPermission() },
            actionLabel: "Open Settings",
            action: { vm.openPhotosSettings() }
          )
          Divider()
          PermissionRow(
            granted: vm.localNetworkStatus == .granted,
            title: localNetworkPermissionTitle,
            secondaryLabel: vm.localNetworkStatus == .granted ? nil : "Prompt / Check LAN",
            secondaryAction: { vm.requestLocalNetworkPermission() },
            actionLabel: "Open Settings",
            action: { vm.openLocalNetworkSettings() }
          )
        }

        Divider().padding(.vertical, 2)

        HStack(spacing: 10) {
          Button("Request & Verify All Permissions") {
            Task { await vm.bootstrapPermissions(interactive: true) }
          }
          .buttonStyle(.borderedProminent)
          .disabled(vm.isBootstrappingPermissions)

          if !vm.fullDiskAccessGranted {
            Button("Relaunch App") { vm.relaunchApp() }
          }

          Spacer()

          Toggle(
            "Messages Relay · All Google accounts",
            isOn: Binding(
              get: { vm.multiConfig.messagesGmailEnabled },
              set: { enabled in
                vm.multiConfig.messagesGmailEnabled = enabled
                vm.googleRelaySwitchChanged()
              })
          )
          .toggleStyle(.switch)
          .disabled(
            vm.changingGoogleSwitch || vm.googleBusy || vm.isAuthenticating || vm.isRunningSmokeTest
              || vm.isSyncingContacts)
        }
      }

      RelayCard(
        title: "Rate Limits, Power & Schedule Guardrails",
        subtitle: "Prevent LAN/NAS saturation and pause heavy backfills on battery or quiet hours.",
        systemImage: "speedometer",
        tint: .purple
      ) {
        HStack(spacing: 8) {
          let t = vm.multiConfig.throttle
          RelayPill(
            text: t.maxItemsPerMinute > 0 ? "\(t.maxItemsPerMinute) items/min" : "Unlimited Rate",
            tint: t.maxItemsPerMinute > 0 ? .blue : .secondary
          )
          RelayPill(
            text: t.maxUploadMBPerSecond > 0
              ? "\(Int(t.maxUploadMBPerSecond)) MB/s Cap" : "Unlimited Speed",
            tint: t.maxUploadMBPerSecond > 0 ? .blue : .secondary
          )
          if t.batchCooldownSeconds > 0 {
            RelayPill(text: "\(Int(t.batchCooldownSeconds))s Cooldown", tint: .indigo)
          }
          if t.pauseOnBatteryPower || t.pauseInLowPowerMode {
            RelayPill(text: "Power Guard On", tint: .green)
          }
          if t.quietHoursEnabled {
            RelayPill(
              text: String(format: "Quiet %02d–%02d", t.quietHoursStartHour, t.quietHoursEndHour),
              tint: .indigo
            )
          }
          Spacer()
          Button("Configure Limits…") {
            showThrottleSheet = true
          }
          .controlSize(.small)
        }
      }

      RelayCard(
        title: "Configured Relays & Live Progress",
        subtitle:
          "Live unified status, throughput, pause/resume, and quick edit controls for every configured relay.",
        systemImage: "waveform.path.ecg",
        tint: .teal
      ) {
        if vm.relayProgressCards.isEmpty {
          Text("No relays enabled yet. Open Connections to add an account or storage.")
            .font(.callout)
            .foregroundStyle(.secondary)
        } else {
          VStack(spacing: 12) {
            ForEach(vm.relayProgressCards) { card in
              OverviewRelayProgressCard(
                card: card,
                vm: vm,
                onTogglePause: { vm.toggleRelayCardPause(id: card.id) },
                onRunOrStop: { vm.runRelayCardAction(id: card.id) },
                onEdit: { edit(card.editSection) }
              )
            }
          }
        }
      }

      if let offNAS = vm.offNASStatus {
        RelayCard(
          title: "Off-NAS Replication Marker",
          systemImage: offNAS.state == .ok ? "checkmark.icloud.fill" : "exclamationmark.icloud",
          tint: offNAS.state == .ok ? .green : .orange
        ) {
          HStack {
            RelayPill(
              text: offNAS.state.rawValue.uppercased(),
              tint: offNAS.state == .ok ? .green : .orange
            )
            Text(offNAS.detail)
              .font(.callout)
              .foregroundStyle(.secondary)
          }
        }
      }
    }
    .sheet(isPresented: $showThrottleSheet) {
      RelayThrottleSettingsSheet(vm: vm)
    }
  }

  private var localNetworkPermissionTitle: String {
    switch vm.localNetworkStatus {
    case .granted:
      return "Local Network (LAN): Authorized (LAN Immich / Bonjour / SMB reachable)"
    case .denied:
      return "Local Network (LAN): Denied — enable Mac Relay in System Settings -> Local Network"
    case .unknown:
      return "Local Network (LAN): Click Prompt / Check LAN to verify local server access"
    }
  }
}

private struct OverviewRelayProgressCard: View {
  let card: RelayCardSnapshot
  @ObservedObject var vm: RelayViewModel
  let onTogglePause: () -> Void
  let onRunOrStop: () -> Void
  let onEdit: () -> Void

  private var stateTint: Color {
    switch card.state {
    case .running, .syncing: return card.state == .syncing ? .blue : .green
    case .paused, .pausedPower, .pausedSchedule, .pausedRateLimit: return .orange
    case .idle: return .secondary
    case .pausedDiskFull, .permissionDenied, .destinationOffline, .degraded, .error: return .red
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(alignment: .top, spacing: 12) {
        RelayIconBadge(systemImage: card.systemImage, tint: card.tint, size: 36)

        VStack(alignment: .leading, spacing: 3) {
          HStack(spacing: 8) {
            Text(card.title)
              .font(.headline)
            RelayPill(text: card.state.displayLabel, tint: stateTint)
            if card.isBusy {
              ProgressView().controlSize(.mini)
            }
          }
          Text(card.destinationSummary)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
        }

        Spacer(minLength: 8)

        HStack(spacing: 6) {
          if card.id == "photos_archive" {
            if card.isBusy {
              Button("Stop") { onRunOrStop() }.controlSize(.small)
            } else if !vm.photosBackupPaused && vm.multiConfig.photos.enabled
              && vm.multiConfig.photos.liveWatchEnabled
            {
              Button("Pause") { onTogglePause() }.controlSize(.small)
            }
          } else if UUID(uuidString: card.id) == nil {
            Button(card.isPaused ? "Resume" : "Pause") { onTogglePause() }
              .controlSize(.small)
            Button(card.isBusy ? "Stop" : "Sync Now") { onRunOrStop() }
              .controlSize(.small)
          }
          Button("Edit") {
            onEdit()
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
        }
      }

      if let fraction = card.progressFraction {
        ProgressView(value: fraction)
          .progressViewStyle(.linear)
          .tint(card.isPaused ? .orange : card.tint)
      }

      HStack(spacing: 10) {
        Text(card.progressSummary)
          .font(.caption.weight(.medium))
          .foregroundStyle(.primary)
        Spacer()
        if let tp = card.throughputSummary {
          Text(tp)
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
      }

      if card.id == "photos_archive" {
        PhotosBackupStatus(vm: vm, showCounts: false)
      }
      if let op = card.activeOperation, !op.isEmpty,
        card.id != "photos_archive" || (!card.isPaused && vm.photosBackupFailure == nil)
      {
        Text(op)
          .font(.caption2)
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.middle)
      }

      if let err = card.errorMessage, !err.isEmpty {
        Text(err)
          .font(.caption2)
          .foregroundStyle(.red)
          .lineLimit(2)
      }
    }
    .padding(14)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .fill(Color(nsColor: .windowBackgroundColor).opacity(0.65))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .stroke(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 1)
    )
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
    HStack(spacing: 10) {
      Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
        .font(.body)
        .foregroundStyle(granted ? .green : .orange)
      Text(title)
        .font(.callout)
      Spacer()
      if !granted {
        if let secondaryLabel, let secondaryAction {
          Button(secondaryLabel, action: secondaryAction)
            .controlSize(.small)
        }
        Button(actionLabel, action: action)
          .controlSize(.small)
      }
    }
  }
}

// MARK: - Messages -> Gmail Section (All Original Controls Preserved)

private struct MessagesRelaySectionView: View {
  let primary: Bool
  @ObservedObject var vm: RelayViewModel

  var body: some View {
    TabView {
      if !primary {
        GoogleAccountsView(vm: vm)
          .tabItem { Label("Accounts", systemImage: "person.2") }
      }
      AccountTabView(vm: vm)
        .tabItem { Label("Primary", systemImage: "person.crop.circle.badge.checkmark") }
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
            "Last Immich 2-Way Sync: imported=\(twoWay.importedAssets), favorites=\(twoWay.favoritesSyncedToApple), dates/GPS=\(twoWay.datesOrLocationsSyncedToApple), albums=\(twoWay.albumsSyncedToApple), errors=\(twoWay.errors.count)"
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

// MARK: - Destinations Manager View

private enum DestinationEditorMode: Identifiable {
  case add
  case addPrefilled(DiscoveredService)
  case edit(DestinationConfig)

  var id: String {
    switch self {
    case .add: return "add"
    case .addPrefilled(let svc): return "add-\(svc.id)"
    case .edit(let cfg): return "edit-\(cfg.id)"
    }
  }
}

private struct DestinationsManagerView: View {
  @ObservedObject var vm: RelayViewModel
  var focusedID: String? = nil
  @State private var editorMode: DestinationEditorMode? = nil
  @State private var pendingDelete: DestinationConfig? = nil
  @State private var pendingLibrary: DestinationConfig?
  @State private var isScanningAllServices = false
  @State private var globalScanResult: DiscoveryScanResult? = nil

  var body: some View {
    RelayPageContainer {
      RelayPageHeader(
        title: "Destinations",
        subtitle:
          "Configure Immich servers, auto-mounted NFS/SMB shares, local APFS drives, S3/B2 buckets, and Restic repos."
      ) {
        HStack(spacing: 8) {
          Button {
            discoverAllServices()
          } label: {
            HStack(spacing: 6) {
              if isScanningAllServices {
                ProgressView().controlSize(.small)
              } else {
                Image(systemName: "dot.radiowaves.left.and.right")
              }
              Text(isScanningAllServices ? "Discovering…" : "Discover Services")
            }
          }
          .disabled(isScanningAllServices)

          Button {
            editorMode = .add
          } label: {
            Label("Add Destination", systemImage: "plus")
          }
          .buttonStyle(.borderedProminent)
        }
      }

      if let scan = globalScanResult {
        discoveredServicesCard(scan)
      }

      if let focusedID, !vm.multiConfig.destinations.contains(where: { $0.id == focusedID }) {
        Text("This connection was removed.")
      } else if vm.multiConfig.destinations.isEmpty {
        RelayCard(
          title: "No Destinations Configured",
          subtitle:
            "Add an Immich Server (Direct API), NFS/SMB Share, External Drive, S3/B2 Bucket, or Restic Repo.",
          systemImage: "externaldrive.badge.plus",
          tint: .blue
        ) {
          Button("Add Your First Destination") {
            editorMode = .add
          }
          .buttonStyle(.borderedProminent)
        }
      } else {
        ForEach(vm.multiConfig.destinations.filter { focusedID == nil || $0.id == focusedID }) {
          dest in
          destinationCard(dest)
          if dest.kind == .immich {
            HStack {
              if vm.multiConfig.assistantLibrary == .immich(dest.id) {
                NavigationLink(
                  "Assistant permissions", value: EditorTarget(.source, MCPSource.immich.rawValue))
                Spacer()
                Button("Stop sharing this library") { vm.setAssistantLibrary(.disabled) }
              } else {
                Button("Use as assistant library…") { pendingLibrary = dest }
                  .disabled(!dest.enabled || dest.immichEndpoints.isEmpty)
              }
            }
          }
        }
      }
    }
    .sheet(item: $editorMode) { mode in
      switch mode {
      case .add:
        DestinationEditorSheet(vm: vm, existing: nil)
      case .addPrefilled(let svc):
        DestinationEditorSheet(vm: vm, existing: nil, prefill: svc)
      case .edit(let cfg):
        DestinationEditorSheet(vm: vm, existing: cfg)
      }
    }
    .alert(
      "Change the library assistants can read?",
      isPresented: Binding(
        get: { pendingLibrary != nil }, set: { if !$0 { pendingLibrary = nil } }),
      presenting: pendingLibrary
    ) { dest in
      Button("Use this library") { vm.setAssistantLibrary(.immich(dest.id)) }
      Button("Cancel", role: .cancel) {}
    } message: { dest in
      Text(
        "All assistants with Immich permission will be able to read “" + dest.name
          + "” in place of the previous library. Photo backups stay the same.")
    }
    .alert(
      "Remove Destination?",
      isPresented: Binding(
        get: { pendingDelete != nil },
        set: { if !$0 { pendingDelete = nil } }
      ),
      presenting: pendingDelete
    ) { dest in
      Button("Remove", role: .destructive) {
        vm.deleteDestination(id: dest.id)
        pendingDelete = nil
      }
      Button("Cancel", role: .cancel) {
        pendingDelete = nil
      }
    } message: { dest in
      Text(
        "Remove '\(dest.name)' from Mac Relay destinations? Already uploaded or archived files on your server or drive are never deleted."
      )
    }
  }

  private func discoveredServicesCard(_ scan: DiscoveryScanResult) -> some View {
    RelayCard(
      title: "Discovered Network Services",
      subtitle: String(
        format:
          "Scanned %d LAN hosts, %d Tailscale peers, %d Bonjour responders in %.1fs.",
        scan.scannedLANHosts,
        scan.scannedTailscalePeers,
        scan.bonjourCandidates,
        scan.durationSeconds
      ),
      systemImage: "dot.radiowaves.left.and.right",
      tint: .teal
    ) {
      if scan.services.isEmpty {
        HStack {
          Text("No Immich, SMB, NFS, or MinIO services detected on standard ports.")
            .font(.caption)
            .foregroundStyle(.secondary)
          Spacer()
          Button("Dismiss") { globalScanResult = nil }
            .controlSize(.small)
        }
      } else {
        VStack(alignment: .leading, spacing: 8) {
          ForEach(scan.services) { svc in
            HStack(spacing: 10) {
              RelayIconBadge(
                systemImage: svc.serviceType.systemImageName,
                tint: svc.serviceType.defaultDestinationKind.tintColor,
                size: 28
              )
              RelayPill(text: svc.serviceType.shortTag, tint: .blue)
              RelayPill(
                text: svc.origin.badgeText,
                tint: svc.origin == .tailscale ? .teal : .secondary
              )
              if let ver = svc.version {
                RelayPill(text: ver, tint: .green)
              }
              Text(svc.canonicalURL)
                .font(.caption.monospaced())
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
              Spacer()
              Button("Configure") {
                editorMode = .addPrefilled(svc)
              }
              .controlSize(.small)
              .buttonStyle(.borderedProminent)
            }
          }
          HStack {
            Spacer()
            Button("Clear Results") { globalScanResult = nil }
              .controlSize(.small)
          }
        }
      }
    }
  }

  private func discoverAllServices() {
    isScanningAllServices = true
    Task {
      let res = await vm.scanNetworkForServices(
        serviceTypes: Set(DiscoveredServiceType.allCases),
        includeExtendedPorts: false,
        allowSelfSignedTLS: false
      )
      isScanningAllServices = false
      globalScanResult = res
    }
  }

  private func destinationCard(_ dest: DestinationConfig) -> some View {
    let isPrimary = vm.multiConfig.photos.primaryDestinationID == dest.id
    return RelayCard {
      HStack(alignment: .top, spacing: 12) {
        RelayIconBadge(systemImage: dest.kind.systemImage, tint: dest.kind.tintColor, size: 38)

        VStack(alignment: .leading, spacing: 6) {
          HStack(spacing: 8) {
            Text(dest.name)
              .font(.headline)
            RelayPill(text: dest.kind.displayName, tint: dest.kind.tintColor)
            if isPrimary {
              RelayPill(text: "PHOTOS PRIMARY", tint: .blue, systemImage: "star.fill")
            }
            if !dest.enabled {
              RelayPill(text: "Disabled", tint: .secondary)
            }
          }

          destinationDetails(dest)
        }

        Spacer(minLength: 8)

        HStack(spacing: 6) {
          if !isPrimary {
            Button("Set Primary") {
              vm.setPrimaryPhotosDestination(dest.id)
            }
            .controlSize(.small)
          }

          Button(dest.kind == .smbNAS && !dest.shareEndpoints.isEmpty ? "Test & Mount" : "Test") {
            vm.testDestinationHealth(dest)
          }
          .controlSize(.small)

          Button("Edit") {
            editorMode = .edit(dest)
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)

          Button(role: .destructive) {
            pendingDelete = dest
          } label: {
            Image(systemName: "trash")
          }
          .buttonStyle(.borderless)
          .help("Remove destination")
        }
        .disabled(vm.isRunningPhotosTask || vm.isRunningAdditionalSources)
      }

      if let status = vm.destinationHealthResults[dest.id] {
        let isOK = status.hasPrefix("OK")
        HStack(spacing: 8) {
          Image(systemName: isOK ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
            .foregroundStyle(isOK ? .green : .red)
          Text(status)
            .font(.caption)
            .foregroundStyle(isOK ? Color.primary : Color.red)
            .textSelection(.enabled)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill((isOK ? Color.green : Color.red).opacity(0.08))
        )
      }
    }
  }

  @ViewBuilder
  private func destinationDetails(_ dest: DestinationConfig) -> some View {
    switch dest.kind {
    case .immich:
      if dest.immichEndpoints.isEmpty {
        Text("No server URLs configured yet — click Edit to add LAN or Tailscale URL.")
          .font(.caption)
          .foregroundStyle(.orange)
      } else {
        VStack(alignment: .leading, spacing: 4) {
          ForEach(Array(dest.immichEndpoints.enumerated()), id: \.element.id) { idx, ep in
            HStack(spacing: 6) {
              Text("#\(idx + 1)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
              RelayPill(text: ep.label, tint: .secondary)
              Text(ImmichDestination.normalizeServerURL(ep.shareURL))
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            }
          }
        }
      }
      HStack(spacing: 6) {
        if vm.hasDestinationSecret(account: dest.keychainAccount) {
          RelayPill(text: "API Key Saved", tint: .green, systemImage: "lock.fill")
        } else {
          RelayPill(text: "API Key Missing", tint: .orange, systemImage: "key")
        }
        if dest.immichSyncAlbums { RelayPill(text: "Albums", tint: .secondary) }
        if dest.immichSyncStacks { RelayPill(text: "Stacks", tint: .secondary) }
        if dest.immichSyncTags { RelayPill(text: "Tags", tint: .secondary) }
        if dest.immichSyncPeopleAndFaces { RelayPill(text: "People & Faces", tint: .secondary) }
        if dest.immichAllowSelfSignedTLS { RelayPill(text: "Self-Signed TLS", tint: .orange) }
        if ImmichTwoWaySyncOptions(from: dest).anyEnabled {
          RelayPill(text: "2-Way Sync On", tint: .teal)
        }
      }
      .padding(.top, 2)

    case .smbNAS:
      if !dest.shareEndpoints.isEmpty {
        VStack(alignment: .leading, spacing: 4) {
          ForEach(Array(dest.shareEndpoints.enumerated()), id: \.element.id) { idx, ep in
            HStack(spacing: 6) {
              Text("#\(idx + 1)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
              RelayPill(text: ep.label, tint: .secondary)
              Text(ep.shareURL)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            }
          }
        }
      }
      if !dest.rootPath.isEmpty {
        Text("Mount path: \(dest.rootPath)")
          .font(.caption.monospaced())
          .foregroundStyle(.secondary)
          .textSelection(.enabled)
      }
      HStack(spacing: 6) {
        let sub = dest.archiveSubpath.isEmpty ? "share root" : dest.archiveSubpath
        RelayPill(text: "Subpath: \(sub)", tint: .secondary)
        RelayPill(
          text: dest.requireNetworkFilesystem ? "Network Mount Guard On" : "Mount Guard Off",
          tint: dest.requireNetworkFilesystem ? .green : .secondary
        )
      }

    case .localVolume:
      Text(dest.rootPath.isEmpty ? "(No path set)" : dest.rootPath)
        .font(.caption.monospaced())
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
      RelayPill(text: "UUID: \(dest.expectedVolumeUUID ?? "Not Locked")", tint: .teal)

    case .s3Compatible:
      Text("\(dest.s3Endpoint)/\(dest.s3Bucket)/\(dest.s3Prefix)")
        .font(.caption.monospaced())
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
      RelayPill(
        text: vm.hasDestinationSecret(account: dest.keychainAccount)
          ? "Keys in Keychain" : "Keys Missing",
        tint: vm.hasDestinationSecret(account: dest.keychainAccount) ? .green : .orange,
        systemImage: "lock.fill"
      )

    case .restic:
      Text(dest.resticRepo.isEmpty ? "(No repository configured)" : dest.resticRepo)
        .font(.caption.monospaced())
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
      RelayPill(
        text: vm.hasDestinationSecret(account: dest.keychainAccount)
          ? "Passphrase in Keychain" : "Passphrase Missing",
        tint: vm.hasDestinationSecret(account: dest.keychainAccount) ? .green : .orange,
        systemImage: "lock.fill"
      )
    }
  }
}

// MARK: - Additional Sources View

private struct AdditionalSourcesView: View {
  @ObservedObject var vm: RelayViewModel

  var body: some View {
    RelayPageContainer {
      RelayPageHeader(
        title: "Additional Apple Sources",
        subtitle:
          "Read-only immutable archival for Voice Memos, Apple Notes, and Contacts snapshots."
      ) {
        Button {
          vm.runAdditionalSourcesNow()
        } label: {
          HStack(spacing: 6) {
            if vm.isRunningAdditionalSources {
              ProgressView().controlSize(.small)
            }
            Text("Sync Enabled Sources Now")
          }
        }
        .buttonStyle(.borderedProminent)
        .disabled(vm.isRunningAdditionalSources)
      }

      if let res = vm.additionalSourcesResult {
        RelayCard {
          Text(res)
            .font(.callout)
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
        }
      }

      RelayCard(
        title: "Voice Memos -> Archive",
        systemImage: "waveform",
        tint: .pink
      ) {
        Toggle(
          "Enable Voice Memos backup", isOn: $vm.multiConfig.additionalSources.voiceMemosEnabled
        )
        .onChange(of: vm.multiConfig.additionalSources.voiceMemosEnabled) { _, _ in
          vm.saveMultiConfig()
        }
        RelayLabeledInput("Recordings Path") {
          TextField("", text: $vm.multiConfig.additionalSources.voiceMemosSourcePath)
        }
        destinationPicker(
          "Destination",
          selection: Binding(
            get: { vm.multiConfig.additionalSources.voiceMemosDestinationID ?? "" },
            set: {
              vm.multiConfig.selectPrimary($0.isEmpty ? nil : $0, for: .voiceMemos)
              vm.saveMultiConfig()
            }
          )
        )
      }

      RelayCard(
        title: "Apple Notes -> Markdown Archive (Read-Only)",
        systemImage: "note.text",
        tint: .yellow
      ) {
        Toggle("Enable Apple Notes archival", isOn: $vm.multiConfig.additionalSources.notesEnabled)
          .onChange(of: vm.multiConfig.additionalSources.notesEnabled) { _, _ in
            vm.saveMultiConfig()
          }
        RelayLabeledInput("NoteStore.sqlite Path") {
          TextField("", text: $vm.multiConfig.additionalSources.notesDatabasePath)
        }
        destinationPicker(
          "Destination",
          selection: Binding(
            get: { vm.multiConfig.additionalSources.notesDestinationID ?? "" },
            set: {
              vm.multiConfig.selectPrimary($0.isEmpty ? nil : $0, for: .notes)
              vm.saveMultiConfig()
            }
          )
        )
      }

      RelayCard(
        title: "Apple Contacts -> vCard + JSON Snapshot",
        systemImage: "person.text.rectangle",
        tint: .green
      ) {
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
              vm.multiConfig.selectPrimary($0.isEmpty ? nil : $0, for: .contacts)
              vm.saveMultiConfig()
            }
          )
        )
      }
    }
  }

  private func destinationPicker(_ title: String, selection: Binding<String>) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      Text(title)
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
      Picker("", selection: selection) {
        Text("(None)").tag("")
        ForEach(vm.multiConfig.destinations.filter { ArchiveSource.notes.accepts($0.kind) }) { d in
          Text("\(d.name) [\(d.kind.displayName)]").tag(d.id)
        }
      }
      .labelsHidden()
    }
  }
}

// MARK: - Unified Activity & Reports

private struct ActivityAndReportsView: View {
  @ObservedObject var vm: RelayViewModel

  var body: some View {
    RelayPageContainer {
      RelayPageHeader(
        title: "Activity & Reports",
        subtitle:
          "Live multi-pipeline event log and quick access to local configs, state DBs, and logs."
      )

      RelayCard(title: "Local Files & Diagnostics", systemImage: "folder", tint: .blue) {
        HStack(spacing: 8) {
          Button("Reveal Messages Config") { vm.openConfigFile() }
          Button("Reveal Multi-Relay Config") { vm.openMultiConfigFile() }
          Button("Open Logs Folder") { vm.openLogsFolder() }
          Button("Open State Folder") { vm.openStateFolder() }
        }
      }

      RelayCard(
        title: "Unified Multi-Pipeline Activity",
        systemImage: "list.bullet.rectangle",
        tint: .secondary
      ) {
        if vm.unifiedEvents.isEmpty {
          Text("No activity logged in this session yet.")
            .font(.callout)
            .foregroundStyle(.secondary)
        } else {
          VStack(alignment: .leading, spacing: 6) {
            ForEach(vm.unifiedEvents.prefix(150)) { ev in
              HStack(alignment: .top, spacing: 8) {
                Text(ev.timestamp, style: .time)
                  .font(.caption2.monospacedDigit())
                  .foregroundStyle(.secondary)
                RelayPill(
                  text: ev.pipelineID,
                  tint: ev.level == .error ? .red : (ev.level == .warning ? .orange : .secondary)
                )
                Text(ev.summary)
                  .font(.caption)
                  .foregroundStyle(
                    ev.level == .error ? .red : (ev.level == .warning ? .orange : .primary)
                  )
                  .textSelection(.enabled)
              }
              Divider()
            }
          }
        }
      }
    }
  }
}

// MARK: - Existing Messages Tabs (100% Intact)

private struct AccountTabView: View {
  @ObservedObject var vm: RelayViewModel

  var body: some View {
    Form {
      Section("Primary account sources") {
        MessagesSourceControl(config: $vm.config, save: vm.saveConfig)
        Toggle("Apple Contacts → Google Contacts", isOn: $vm.config.enableContactEnrichmentSync)
          .onChange(of: vm.config.enableContactEnrichmentSync) { _, _ in vm.saveConfig() }

      }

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
            ? "An internal Workspace sign-in is limited to your organization. Use an external client for personal Gmail."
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
              .disabled(
                vm.isAuthenticating || vm.googleBusy || vm.isSyncingContacts
                  || vm.isRunningSmokeTest)
          }
          Button(vm.isSignedIn ? "Re-authenticate" : "Sign in with Google") {
            vm.signInWithGoogle()
          }
          .buttonStyle(.borderedProminent)
          .disabled(vm.isAuthenticating || vm.googleBusy)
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
            .disabled(
              !vm.isSignedIn || vm.isRunningSmokeTest || !vm.multiConfig.messagesGmailEnabled
                || !vm.config.enableContactEnrichmentSync
                || !(vm.config.relaySMS || vm.config.relayIMessages))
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
          "Only inspects handles seen in your Messages conversations. If a contact already exists in Google (matched by phone or email), it appends missing values without overwriting existing fields or creating duplicates."
        )
        .font(.caption)
        .foregroundStyle(.secondary)

        HStack {
          Button("Preview Changes (Dry Run)") {
            vm.runContactsSync(dryRun: true)
          }
          .disabled(
            vm.isSyncingContacts || !vm.isSignedIn || !vm.multiConfig.messagesGmailEnabled
              || !vm.config.enableContactEnrichmentSync)

          Button("Sync Now") {
            vm.runContactsSync(dryRun: false)
          }
          .buttonStyle(.borderedProminent)
          .disabled(
            vm.isSyncingContacts || !vm.isSignedIn || !vm.multiConfig.messagesGmailEnabled
              || !vm.config.enableContactEnrichmentSync)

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
              Text("All named Messages contacts are already up to date in Google Contacts.")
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
          Button(
            vm.isPaused ? "Resume Primary" : (vm.isRelayRunning ? "Pause Primary" : "Start Primary")
          ) {
            vm.togglePause()
          }
          .buttonStyle(.borderedProminent)
          .disabled(!vm.isSignedIn || !vm.multiConfig.messagesGmailEnabled)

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
            .disabled(
              !vm.isSignedIn || vm.isPaused || !vm.multiConfig.messagesGmailEnabled
                || !(vm.config.relaySMS || vm.config.relayIMessages))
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
