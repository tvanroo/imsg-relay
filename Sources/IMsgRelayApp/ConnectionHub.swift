import IMsgRelayCore
import PhotosRelayCore
import RelayCore
import RelayMCP
import RelayReadModel
import SwiftUI

enum HubScope: String, CaseIterable {
  case all = "All"
  case mac = "This Mac"
  case google = "Google"
  case archive = "Storage"
  case local = "Local MCP"
  case cloud = "Cloud"
}

/// IDs are namespaced by connection type. Names can change or repeat.
private struct HubRow: Identifiable {
  let id: String
  let scope: HubScope
  let icon: String
  let tint: Color
  let title: String
  let detail: String
  let status: String
  let target: EditorTarget
  var destination: String? = nil
  var twoWay = false
  var endpoint: CopyEndpoint?
  var opensRoutes = false
  var guidance: String?

  func matches(_ search: String) -> Bool {
    [title, destination ?? "", scope.rawValue, detail, status].joined(separator: " ")
      .localizedCaseInsensitiveContains(search)
  }
}

struct ConnectionHub: View {
  @ObservedObject var vm: RelayViewModel
  @ObservedObject var mcpVM: RelayMCPViewModel
  @ObservedObject var voicemail = VoicemailGmailController.shared
  @State private var selectedEndpoint: CopyEndpoint?
  let flows: Bool
  @Binding var query: String
  @Binding var scope: HubScope
  let open: (EditorTarget) -> Void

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

      HStack {
        Picker("Show", selection: $scope) {
          ForEach(HubScope.allCases.filter { !flows || $0 != .mac }, id: \.self) {
            Text($0.rawValue).tag($0)
          }
        }
        .pickerStyle(.segmented).labelsHidden()
        TextField("Search", text: $query).textFieldStyle(.roundedBorder)
          .frame(minWidth: 110, maxWidth: 210)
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
                        selectedEndpoint = endpoint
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
                        selectedEndpoint = endpoint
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
    .sheet(item: $selectedEndpoint) { endpoint in
      CopyRouteEditor(vm: vm, endpoint: endpoint, open: open)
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
      ? "Google off"
      : !enabled
        ? "Paused"
        : !connected ? "Sign in" : config.dryRun ? "Dry run" : running ? "Running" : "Stopped"
    let prefix = "google/" + id
    let label = name.isEmpty ? "" : name + " · "
    let account = CopyEndpoint.google(id)
    let voice = voicemail.flowStatus(.init(account: destination, config: config), vm: vm)
    let policy = vm.multiConfig.routePolicy
    func status(_ source: CopyEndpoint, to destination: CopyEndpoint? = nil) -> String {
      let issues = policy.blockers(for: CopyRoute(from: source, to: destination ?? account))
      if issues == [.paused] { return "Paused" }
      return issues.isEmpty ? state : "Blocked"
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
          detail: label + summary, status: accountStatus,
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
          opensRoutes: policy.paused.contains(CopyRoute(from: .messages, to: account))))
    }
    if let voice {
      let transport = config.gmailTransport == .imapAppPassword ? "IMAP" : "Gmail API"
      rows.append(
        HubRow(
          id: prefix + "/voicemail", scope: .google, icon: "recordingtape",
          tint: .indigo, title: "Voicemail",
          detail: label + transport + " · " + config.voicemailLabel,
          status: voice.badge, target: target, destination: address, endpoint: account,
          opensRoutes: voice.opensRoutes, guidance: voice.guidance))
    }
    if config.enableContactEnrichmentSync {
      rows.append(
        HubRow(
          id: prefix + "/contacts", scope: .google, icon: "person.crop.circle",
          tint: .green, title: "Contacts",
          detail: label + "Google Contacts · Independent of chat filters",
          status: status(.contacts), target: target, destination: address, endpoint: account,
          opensRoutes: policy.paused.contains(CopyRoute(from: .contacts, to: account))))
      if config.enableTwoWayContactSync {
        rows.append(
          HubRow(
            id: prefix + "/contacts-import", scope: .google, icon: "person.crop.circle",
            tint: .green, title: address, detail: label + "Google Contacts changes",
            status: status(account, to: .contacts), target: target, destination: "Contacts",
            endpoint: account,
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
            tint: dest.kind.tintColor, title: dest.name, detail: roles.joined(separator: " · "),
            status: dest.enabled ? "Enabled" : "Off", target: EditorTarget(.destinations, dest.id),
            endpoint: .storage(dest.id)))
        continue
      }
      for source in sources {
        let photo = source == .photos
        let role = photo ? (primary ? "Primary archive" : "Additional copy") : "Backup"
        let state = archiveState(source, dest: dest)
        let routePaused =
          state == "Paused"
          && config.routePolicy.paused.contains(
            CopyRoute(from: source.endpoint, to: .storage(dest.id)))
        rows.append(
          HubRow(
            id: "storage/" + dest.id + "/" + source.rawValue, scope: .archive,
            icon: dest.kind.systemImage, tint: dest.kind.tintColor, title: source.rawValue,
            detail: !routePaused && state == "Paused" && vm.photosBackupPaused && photo
              ? "Open to resume the photo backup" : role + " · " + dest.kind.displayName,
            status: state,
            target: EditorTarget(.archiveFlows), destination: dest.name,
            endpoint: .storage(dest.id),
            opensRoutes: routePaused, guidance: routePaused ? "Open Routes to resume." : nil))
      }
      if reverse {
        rows.append(
          HubRow(
            id: "import/" + dest.id, scope: .archive, icon: "photo.stack",
            tint: .indigo, title: dest.name, detail: "Immich · Selected imports and changes",
            status: config.activeImport(from: dest.id) == nil ? "Blocked" : "Manual",
            target: EditorTarget(.destinations, dest.id),
            destination: "Apple Photos", endpoint: .storage(dest.id)))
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
            target: EditorTarget(.archiveFlows), destination: "Missing destination"))
      }
    }
    return rows
  }

  private func archiveState(_ source: ArchiveSource, dest: DestinationConfig) -> String {
    if !source.accepts(dest.kind) { return "Incompatible" }
    if !dest.enabled { return "Storage off" }
    if !vm.multiConfig.isEnabled(source) { return "Off" }
    let issues = vm.multiConfig.routePolicy.blockers(
      for: CopyRoute(from: source.endpoint, to: .storage(dest.id)))
    if !issues.isEmpty { return issues == [.paused] ? "Paused" : "Blocked" }
    if vm.multiConfig.primaryID(for: source) == nil { return "Primary unavailable" }
    if source != .photos { return "Manual" }
    if vm.photosBackupPaused { return "Paused" }
    if vm.isRunningPhotosBackup { return "Backing up" }
    if vm.photosBackupFailure != nil { return "Check Photos" }
    if !vm.photosAuthorization.canReadAssets { return "Needs access" }
    if vm.photosPipelineState == .error { return "Check Photos" }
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
            ? "Read on demand · Local MCP" : "Read on demand · " + sources,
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
    for grant in mcpVM.grants where !grant.isRevoked && grant.revokedAt == nil {
      guard grant.deviceId == mcpVM.cloudState.deviceId else { continue }
      let allowed = mcpVM.effectiveCloudSources(for: grant)
      let expired = grant.expiresAt <= Date()
      let detail =
        "Read on demand · Expires " + grant.expiresAt.formatted(date: .abbreviated, time: .omitted)
      rows.append(
        HubRow(
          id: "cloud/" + grant.grantId, scope: .cloud, icon: "lock.icloud",
          tint: .teal, title: flows ? names(allowed) : grant.connectionLabel,
          detail: flows ? detail : names(allowed) + " · " + detail,
          status: expired ? "Expired" : allowed.isEmpty ? "Blocked" : cloudStatus,
          target: EditorTarget(.cloudBridge, grant.grantId),
          destination: flows ? grant.connectionLabel : nil))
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

private struct HubRowView: View {
  let row: HubRow

  var body: some View {
    HStack(spacing: 12) {
      RelayIconBadge(systemImage: row.icon, tint: row.tint)
      VStack(alignment: .leading, spacing: 4) {
        HStack {
          Text(row.title)
          if let destination = row.destination {
            Image(systemName: row.twoWay ? "arrow.left.arrow.right" : "arrow.right")
              .foregroundStyle(.secondary)
              .accessibilityLabel(row.twoWay ? "two-way sync with" : "to")
            Text(destination)
          }
        }
        .font(.headline).fixedSize(horizontal: false, vertical: true)
        Text(row.detail).foregroundStyle(.secondary).font(.callout)
          .fixedSize(horizontal: false, vertical: true)
        if let guidance = row.guidance {
          Text(guidance).font(.callout).foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      Spacer()
      RelayPill(
        text: row.status,
        tint: ["Running", "Connected", "Enabled"].contains(row.status) ? .green : .secondary)
      Image(systemName: "chevron.right").foregroundStyle(.tertiary)
    }
    .padding(12)
    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
    .overlay(
      RoundedRectangle(cornerRadius: 10).stroke(Color(nsColor: .separatorColor).opacity(0.55))
    )
    .contentShape(Rectangle())
  }
}
