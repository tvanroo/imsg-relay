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
  case assistantMail = "Assistant messages"
  case archiveFlows = "Archive flows"
  case source = "Source permissions"
}

struct EditorTarget: Hashable {
  let section: RelayEditor
  let id: String?
  let archive: ArchiveFocus?

  init(_ section: RelayEditor, _ id: String? = nil) {
    self.section = section
    self.id = id
    self.archive = nil
  }

  init(archive source: ArchiveSource, storageID: String? = nil) {
    section = .archiveFlows
    id = nil
    archive = ArchiveFocus(source: source, storageID: storageID)
  }
}

private enum SidebarSection: String, CaseIterable, Identifiable {
  case overview = "Overview"
  case connections = "Connections"
  case assistants = "AI Assistants"
  case flows = "Flows"
  case activityReports = "Activity & Reports"
  case readme = "README & Guide"

  var id: Self { self }
  var icon: String {
    switch self {
    case .overview: "gauge.with.dots.needle.33percent"
    case .connections: "point.3.connected.trianglepath.dotted"
    case .assistants: "sparkles"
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
  @State private var assistantSearch = ""
  @State private var assistantScope = HubScope.all
  @State private var connectingAssistant = false
  @State private var assistantPosition: String?
  @State private var flowSearch = ""
  @State private var connectionPosition: String?
  @State private var flowPosition: String?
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
    case .assistantMail:
      AssistantMailEditor(vm: mcpVM, target: target.id) { path.append($0) }
    case .archiveFlows:
      ArchiveFlowEditor(vm: vm, focus: target.archive)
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
                selection =
                  [.localMCP, .cloudBridge, .assistantMail].contains(editor)
                  ? .assistants : .connections
                path = [EditorTarget(editor)]
              }
            case .assistants:
              GeometryReader { size in
                AssistantDirectory(
                  rows: mcpVM.assistantRows(
                    immich: vm.multiConfig.assistantImmichDestination?.name),
                  messaging: mcpVM.messagingLabels, browserStep: mcpVM.browserStep,
                  roles: mcpVM.assistantRoleTargets, saveRole: mcpVM.saveAssistantRole,
                  query: $assistantSearch, scope: $assistantScope, position: $assistantPosition,
                  open: { path.append($0) }, connect: { connectingAssistant = true }
                )
                .onChange(of: mcpVM.incomingReview) { _, review in
                  if review != nil { connectingAssistant = false }
                }
                .sheet(isPresented: $connectingAssistant) {
                  ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                      Text("Use free Local MCP on this Mac or Cloud Bridge for remote assistants.")
                      CloudPairingAndGrantsCard(mcpVM: mcpVM, showsHistory: false)
                      DisclosureGroup("Advanced") {
                        HStack {
                          Button("Local access…") {
                            connectingAssistant = false
                            path.append(EditorTarget(.localMCP))
                          }
                          Button("Cloud Bridge settings…") {
                            connectingAssistant = false
                            path.append(EditorTarget(.cloudBridge))
                          }
                        }
                      }
                    }.padding()
                  }
                  .frame(width: 580, height: 420)
                  Button("Done") { connectingAssistant = false }
                    .keyboardShortcut(.cancelAction).padding()
                }
                .frame(width: size.size.width, height: size.size.height)
                .onReceive(
                  NotificationCenter.default.publisher(
                    for: NSApplication.didBecomeActiveNotification)
                ) { _ in
                  Task { await mcpVM.refreshAfterBrowserConsent() }
                }
                .task { await mcpVM.refreshAssistantDirectory() }
              }
            case .connections, .flows:
              let flows = selection == .flows
              // Keep the list's ideal height from expanding the whole split view.
              GeometryReader { size in
                ConnectionHub(
                  vm: vm, mcpVM: mcpVM, flows: flows,
                  query: flows ? $flowSearch : $connectionSearch,
                  scope: flows ? $flowScope : $connectionScope,
                  position: flows ? $flowPosition : $connectionPosition,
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
    // Direct grant and source links can bypass both MCP settings pages.
    .onAppear { mcpVM.setupRelayVM = vm }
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
        """
        Full Disk Access required to read Messages (chat.db). Enable Mac Relay (com.mac-relay.app) in System \
        Settings -> Privacy & Security -> Full Disk Access, then quit & reopen.
        """
    }
    if raw.contains("SERVICE_DISABLED") {
      return
        """
        A required Google Cloud API (Gmail API or People API) is disabled in your project. Click Enable API \
        in Google Cloud, wait ~30s, and retry.
        """
    }
    return raw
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
