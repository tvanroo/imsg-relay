import IMsgRelayCore
import PhotosRelayCore
import RelayCore
import RelayMCP
import RelayReadModel
import SwiftUI

struct ConnectionHub: View {
  @ObservedObject var vm: RelayViewModel
  @ObservedObject var mcpVM: RelayMCPViewModel
  @ObservedObject var voicemail = VoicemailGmailController.shared
  @State private var selectedRoutes: RouteEditorSelection?
  let flows: Bool
  @Binding var query: String
  @Binding var scope: HubScope
  let open: (EditorTarget) -> Void

  private var scopePicker: some View {
    Picker("Show", selection: $scope) {
      ForEach(HubScope.allCases.filter { !flows || $0 != .mac }, id: \.self) {
        Text($0.rawValue).tag($0)
      }
    }
    .pickerStyle(.segmented).labelsHidden()
  }

  private var searchField: some View {
    TextField("Search", text: $query).textFieldStyle(.roundedBorder)
  }

  var body: some View {
    let all = entries()
    let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
    let rows = all.filter {
      (scope == .all || $0.scope == scope) && (search.isEmpty || $0.matches(search))
    }
    VStack(alignment: .leading, spacing: 14) {
      RelayPageHeader(
        title: flows ? "Flows" : "Connections",
        subtitle: flows
          ? "See where copies go and which assistants can read your data on demand."
          : "Manage your Mac sources, accounts, storage and assistants."
      ) {
        Menu {
          Button("Google account…") { open(EditorTarget(.messagesGmail)) }
          Button(flows ? "Archive to storage…" : "Add storage…") {
            open(
              EditorTarget(
                flows && !vm.multiConfig.destinations.isEmpty ? .archiveFlows : .destinations))
          }
          Divider()
          Button("Local assistant…") { open(EditorTarget(.localMCP)) }
          Button("Cloud assistant…") { open(EditorTarget(.cloudBridge)) }
        } label: {
          Label(flows ? "New flow" : "Add connection", systemImage: "plus")
        }
        .fixedSize()
      }

      ViewThatFits(in: .horizontal) {
        HStack {
          scopePicker.fixedSize()
          searchField.frame(minWidth: 130, maxWidth: 210)
        }
        VStack(alignment: .leading) {
          scopePicker
          searchField
        }
      }

      if rows.isEmpty {
        Spacer()
        VStack(spacing: 10) {
          Image(systemName: all.isEmpty ? "arrow.triangle.branch" : "magnifyingglass")
            .font(.largeTitle).foregroundStyle(.secondary)
          Text(all.isEmpty ? "No flows configured" : "No matches").font(.headline)
          if all.isEmpty {
            Text("Choose New flow to connect an account, storage or an assistant.")
          } else {
            Button("Show all") {
              scope = .all
              query = ""
            }
          }
        }.frame(maxWidth: .infinity)
        Spacer()
      } else {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 8) {
            ForEach(HubScope.allCases.filter { $0 != .all }, id: \.self) { group in
              let section = rows.filter { $0.scope == group }
              if !section.isEmpty {
                HStack {
                  Text(group.rawValue).font(.headline)
                  Text(String(section.count)).foregroundStyle(.secondary)
                  Spacer()
                  if flows && group == .archive {
                    Button("Edit archive flows…") { open(EditorTarget(.archiveFlows)) }
                      .buttonStyle(.link)
                  }
                }.padding(.top, 6)
                ForEach(section) { row in
                  HStack(spacing: 8) {
                    Button {
                      if flows, let endpoint = row.endpoint,
                        row.opensRoutes || ["Blocked", "Manual"].contains(row.status)
                      {
                        selectedRoutes = RouteEditorSelection(endpoint: endpoint, route: row.route)
                      } else {
                        open(row.target)
                      }
                    } label: {
                      HubRowView(row: row)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Open settings")
                    if let endpoint = row.endpoint {
                      Button {
                        selectedRoutes = RouteEditorSelection(endpoint: endpoint, route: row.route)
                      } label: {
                        Label("Routes", systemImage: "arrow.triangle.branch")
                          .fixedSize()
                      }
                      .help("Configure routes for " + row.title)
                      .accessibilityLabel(
                        "Configure routes for " + row.title
                          + (row.destination.map { " to " + $0 } ?? ""))
                    }
                  }
                }
              }
            }
          }
        }
      }
    }
    .padding(22)
    .frame(maxWidth: 1024, maxHeight: .infinity, alignment: .topLeading)
    .background(Color(nsColor: .windowBackgroundColor))
    .sheet(item: $selectedRoutes) { selection in
      CopyRouteEditor(
        vm: vm, endpoint: selection.endpoint, focusedRoute: selection.route, open: open)
    }
    .task {
      await mcpVM.refreshHarnesses()
      if mcpVM.isCloudDeviceBound { await mcpVM.refreshCloudStatus() }
    }
  }
}

extension ConnectionHub {
  private func entries() -> [HubRow] {
    var rows: [HubRow] = []
    if !flows {
      for source in MCPSource.allCases where source != .immich {
        let endpoint = CopyEndpoint(source: source.rawValue)
        var roles = [String]()
        if source == .messages { roles.append("Google accounts") }
        if source == .callHistory { roles.append("Calls and voicemail") }
        if let archive = endpoint?.archiveSource {
          let count = vm.multiConfig.destinations.filter {
            vm.multiConfig.routes(archive, to: $0.id)
          }.count
          roles.append(count == 1 ? "1 archive" : "\(count) archives")
        }
        if source == .contacts { roles.append("Google Contacts") }
        let problem = SourceReadiness.unsupportedInBuild(source)
        if let problem {
          roles.append(problem.detail)
        } else {
          if mcpVM.policy.local.contains(source) { roles.append("Local MCP enabled") }
          if mcpVM.policy.remote.contains(source) { roles.append("Cloud Bridge enabled") }
        }
        if roles.isEmpty { roles.append("Check setup and choose assistant permissions") }
        rows.append(
          HubRow(
            id: "mac/" + source.rawValue, scope: .mac, icon: source.systemImage,
            tint: source.tintColor, title: source.displayName,
            detail: roles.joined(separator: " · "),
            status: problem == nil ? "Source" : "Unavailable",
            target: EditorTarget(.source, source.rawValue), endpoint: endpoint))
      }
    }
    if vm.isSignedIn || !vm.config.userEmail.isEmpty {
      rows += googleRows(
        vm.config, id: "primary", name: "Primary", connected: vm.isSignedIn,
        enabled: !vm.isPaused, running: vm.isRelayRunning)
    }
    for account in vm.googleDestinations {
      rows += googleRows(
        account.config, id: account.id.uuidString, name: account.name,
        connected: vm.googleConnected.contains(account.id), enabled: account.isEnabled,
        running: vm.googleServices[account.id] != nil,
        destination: account)
    }
    rows += archiveRows()
    rows += assistantRows()
    return rows
  }

  private func googleRows(
    _ config: RelayConfig, id: String, name: String, connected: Bool,
    enabled: Bool, running: Bool, destination: GoogleDestination? = nil
  ) -> [HubRow] {
    let target = EditorTarget(.messagesGmail, id)
    let address = config.userEmail.isEmpty ? "Primary account" : config.userEmail
    let state =
      !vm.multiConfig.messagesGmailEnabled
      ? GoogleSync.offBadge
      : !enabled
        ? "Paused"
        : !connected ? "Sign in" : config.dryRun ? "Dry run" : running ? "Running" : "Stopped"
    let prefix = "google/" + id
    let label = name.isEmpty ? "" : name + " · "
    let account = CopyEndpoint.google(id)
    var voice = voicemail.flowStatus(.init(account: destination, config: config), vm: vm)
    let policy = vm.multiConfig.routePolicy
    func status(_ source: CopyEndpoint, to destination: CopyEndpoint? = nil) -> String {
      let route = CopyRoute(from: source, to: destination ?? account)
      let issues = vm.multiConfig.googleIssues(
        for: route, enabled: enabled, connected: connected, settings: config)
      return policy.restrictionStatus(for: route, issues: issues) ?? state
    }
    if voice?.opensRoutes == true && voice?.badge == "Paused" && status(.voicemail) == "Blocked" {
      voice = VoicemailFlowStatus(
        badge: "Blocked", guidance: "Open Routes to review the pause and account settings.",
        opensRoutes: true)
    }
    if !flows {
      let hasOtherSources =
        config.relayIMessages || config.relaySMS || config.enableContactEnrichmentSync
      let summary =
        hasOtherSources
        ? config.sourceSummary + (voice != nil ? " · Voicemail" : "")
        : voice != nil ? "Voicemail" : "No sources selected"
      let accountStatus =
        hasOtherSources
        ? (voice?.guidance == nil ? state : "Check voicemail")
        : voice?.badge ?? state
      return [
        HubRow(
          id: prefix, scope: .google, icon: "envelope", tint: .blue, title: address,
          detail: label + summary,
          status: vm.multiConfig.messagesGmailEnabled ? accountStatus : GoogleSync.offBadge,
          target: target, endpoint: account, guidance: voice?.guidance)
      ]
    }
    var rows: [HubRow] = []
    if config.relayIMessages || config.relaySMS {
      var messages = config
      messages.enableContactEnrichmentSync = false
      let delivery = config.gmailTransport == .imapAppPassword ? "IMAP" : "Gmail API"
      rows.append(
        HubRow(
          id: prefix + "/messages", scope: .google, icon: "bubble.left.and.bubble.right",
          tint: .blue, title: "Messages", detail: label + delivery + " · " + messages.sourceSummary,
          status: status(.messages), target: target, destination: address, endpoint: account,
          route: CopyRoute(from: .messages, to: account),
          opensRoutes: policy.paused.contains(CopyRoute(from: .messages, to: account))))
    }
    if let voice {
      let transport = config.gmailTransport == .imapAppPassword ? "IMAP" : "Gmail API"
      rows.append(
        HubRow(
          id: prefix + "/voicemail", scope: .google, icon: "recordingtape",
          tint: .indigo, title: "Voicemail",
          detail: label + transport + " · " + config.voicemailLabel,
          status: voice.badge, target: target,
          destination: address, endpoint: account,
          route: CopyRoute(from: .voicemail, to: account), opensRoutes: voice.opensRoutes,
          guidance: voice.guidance))
    }
    if config.enableContactEnrichmentSync {
      rows.append(
        HubRow(
          id: prefix + "/contacts", scope: .google, icon: "person.crop.circle",
          tint: .green, title: "Contacts",
          detail: label + "Google Contacts · Independent of chat filters",
          status: status(.contacts), target: target, destination: address, endpoint: account,
          route: CopyRoute(from: .contacts, to: account),
          opensRoutes: policy.paused.contains(CopyRoute(from: .contacts, to: account))))
      if config.enableTwoWayContactSync {
        rows.append(
          HubRow(
            id: prefix + "/contacts-import", scope: .google, icon: "person.crop.circle",
            tint: .green, title: address, detail: label + "Google Contacts changes",
            status: status(account, to: .contacts), target: target, destination: "Contacts",
            endpoint: account,
            route: CopyRoute(from: account, to: .contacts),
            opensRoutes: policy.paused.contains(CopyRoute(from: account, to: .contacts))))
      }
    }
    return rows
  }

  private func archiveRows() -> [HubRow] {
    let config = vm.multiConfig
    var rows: [HubRow] = []
    let libraryID = config.assistantImmichDestination?.id
    for dest in config.destinations {
      let displayName = config.storageLabel(dest)
      let primary = config.photos.primaryDestinationID == dest.id
      let sources = ArchiveSource.allCases.filter { config.routes($0, to: dest.id) }
      let reverse = dest.hasImportScope
      if !flows {
        var roles = [dest.kind.displayName]
        if !sources.isEmpty {
          roles.append("Receives " + sources.map(\.rawValue).joined(separator: ", "))
        }
        if reverse { roles.append("Updates Apple Photos") }
        if dest.id == libraryID {
          roles.append("Immich source for assistants")
        }
        rows.append(
          HubRow(
            id: "storage/" + dest.id, scope: .archive, icon: dest.kind.systemImage,
            tint: dest.kind.tintColor, title: displayName, detail: roles.joined(separator: " · "),
            status: dest.enabled ? "Enabled" : "Off", target: EditorTarget(.destinations, dest.id),
            endpoint: .storage(dest.id)))
        continue
      }
      for source in sources {
        let photo = source == .photos
        let role = photo ? (primary ? "Primary archive" : "Additional copy") : "Backup"
        let state = archiveState(source, dest: dest)
        let route = CopyRoute(from: source.endpoint, to: .storage(dest.id))
        let routePaused = state == "Paused" && config.routePolicy.paused.contains(route)
        rows.append(
          HubRow(
            id: "storage/" + dest.id + "/" + source.rawValue, scope: .archive,
            icon: dest.kind.systemImage, tint: dest.kind.tintColor, title: source.rawValue,
            detail: !routePaused && state == "Paused" && vm.photosBackupPaused && photo
              ? "Open to resume the photo backup" : role + " · " + dest.kind.displayName,
            status: state,
            target: dest.enabled
              ? EditorTarget(archive: source, storageID: dest.id)
              : EditorTarget(.destinations, dest.id),
            destination: displayName,
            endpoint: .storage(dest.id),
            route: route, opensRoutes: routePaused,
            guidance: routePaused ? "Open Routes to resume." : nil))
      }
      if reverse {
        let route = CopyRoute(from: .storage(dest.id), to: .photos)
        let paused = dest.enabled && config.routePolicy.blockers(for: route) == [.paused]
        let status =
          config.activeImport(from: dest.id) == nil ? (paused ? "Paused" : "Blocked") : "Manual"
        rows.append(
          HubRow(
            id: "import/" + dest.id, scope: .archive, icon: "photo.stack",
            tint: .indigo, title: displayName, detail: "Immich · Selected imports and changes",
            status: status,
            target: EditorTarget(.destinations, dest.id),
            destination: "Apple Photos", endpoint: .storage(dest.id), route: route,
            opensRoutes: paused))
      }
    }
    if flows {
      let ids = Set(config.destinations.map(\.id))
      for source in ArchiveSource.allCases {
        if let id = config.primaryID(for: source) {
          if ids.contains(id) { continue }
        } else if !config.isEnabled(source) {
          continue
        }
        rows.append(
          HubRow(
            id: "missing/" + source.rawValue, scope: .archive,
            icon: "exclamationmark.triangle", tint: .orange, title: source.rawValue,
            detail: "Choose storage to resume this flow.", status: "Blocked",
            target: EditorTarget(archive: source), destination: "Missing destination"))
      }
    }
    return rows
  }

  private func archiveState(_ source: ArchiveSource, dest: DestinationConfig) -> String {
    if !source.accepts(dest.kind) { return "Incompatible" }
    let config = vm.multiConfig
    let route = CopyRoute(from: source.endpoint, to: .storage(dest.id))
    let issues = config.archiveIssues(
      for: source, storage: dest, backupPaused: vm.photosBackupPaused,
      canReadPhotos: vm.photosAuthorization.canReadAssets)
    if let status = config.routePolicy.restrictionStatus(for: route, issues: issues) {
      return status
    }
    if !dest.enabled { return "Storage off" }
    if !config.isEnabled(source) { return "Off" }
    if !config.hasCompatiblePrimary(for: source) { return "Primary unavailable" }
    if source != .photos { return "Manual" }
    if vm.photosBackupPaused { return "Paused" }
    if vm.waitingPhotoStorage.contains(dest.id) { return "Check storage" }
    if vm.isRunningPhotosBackup && vm.photosDeferred.interrupted.contains(dest.id) {
      return "Backing up"
    }
    if vm.photosBackupFailure != nil { return "Check Photos" }
    if !vm.photosAuthorization.canReadAssets { return "Needs access" }
    if let issue = vm.photosPipelineState.backupInterruption,
      vm.photosPipelineState != .destinationOffline || vm.waitingPhotoStorage.isEmpty
    {
      return issue.badge
    }
    return vm.multiConfig.photos.liveWatchEnabled ? "Watch enabled" : "Manual"
  }

  private func assistantRows() -> [HubRow] {
    var rows: [HubRow] = []
    let policy = mcpVM.policy
    func names(_ sources: Set<MCPSource>) -> String {
      guard !sources.isEmpty else { return "No sources" }
      return MCPSource.allCases.filter { sources.contains($0) }.map { source in
        if source == .immich {
          return vm.multiConfig.assistantImmichDestination?.name ?? "Immich (unavailable)"
        }
        return source.displayName
      }.joined(separator: ", ")
    }
    if !flows {
      rows.append(
        HubRow(
          id: "local", scope: .local, icon: "server.rack", tint: .indigo,
          title: "Local access", detail: "Local limits · " + names(policy.supportedLocalSources),
          status: "Settings", target: EditorTarget(.localMCP)))
    }
    for detection in mcpVM.harnessDetections {
      let harness = detection.harness
      let installed = detection.status == .configured
      guard installed || mcpVM.receiptsByHarness[harness] != nil else { continue }
      let effective = mcpVM.effectiveLocalSources(for: harness)
      let sources = names(effective)
      rows.append(
        HubRow(
          id: "local/" + harness.rawValue, scope: .local, icon: "desktopcomputer",
          tint: .indigo, title: flows ? sources : harness.displayName,
          detail: flows
            ? "Read only · Local MCP" : "Read only · " + sources,
          status: !installed ? "Check setup" : effective.isEmpty ? "Blocked" : "Configured",
          target: EditorTarget(.localMCP, harness.rawValue),
          destination: flows ? harness.displayName : nil))
    }
    if !flows {
      rows.append(
        HubRow(
          id: "cloud", scope: .cloud, icon: "lock.icloud", tint: .teal,
          title: "Cloud Bridge", detail: "Remote limits · " + names(policy.supportedRemoteSources),
          status: cloudStatus, target: EditorTarget(.cloudBridge)))
    }
    let now = Date()
    for grant in mcpVM.grants {
      let access = mcpVM.assistantAccess(for: grant, at: now)
      guard access.state != .unavailable else { continue }
      let sources = names(access.allowed)
      let detail = "Read only · " + access.dateLabel
      rows.append(
        HubRow(
          id: "cloud/" + grant.grantId, scope: .cloud, icon: "lock.icloud",
          tint: .teal, title: flows ? sources : grant.connectionLabel,
          detail: flows ? detail : sources + " · " + detail,
          status: access.badge(bridge: cloudStatus),
          target: EditorTarget(.cloudBridge, grant.grantId),
          destination: flows ? grant.connectionLabel : nil, guidance: access.guidance))
    }
    return rows
  }

  private var cloudStatus: String {
    if mcpVM.isUsingMockCloudClient { return "Preview" }
    if !mcpVM.isCloudDeviceBound { return "Set up" }
    if !mcpVM.cloudState.cloudBridgeEnabled { return "Off" }
    return mcpVM.shouldRunCloudTunnel && mcpVM.isTunnelConnected ? "Connected" : "Offline"
  }
}
