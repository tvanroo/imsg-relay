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

  func matches(_ search: String) -> Bool {
    [title, destination ?? "", scope.rawValue, detail, status].joined(separator: " ")
      .localizedCaseInsensitiveContains(search)
  }
}

struct ConnectionHub: View {
  @ObservedObject var vm: RelayViewModel
  @ObservedObject var mcpVM: RelayMCPViewModel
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
                  Button {
                    open(row.target)
                  } label: {
                    HubRowView(row: row)
                  }
                  .buttonStyle(.plain)
                  .accessibilityHint("Open settings")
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
    .task {
      await mcpVM.refreshHarnesses()
      if mcpVM.isCloudDeviceBound { await mcpVM.refreshCloudStatus() }
    }
  }

  private func entries() -> [HubRow] {
    var rows: [HubRow] = []
    if !flows {
      for source in MCPSource.allCases where source != .immich {
        var roles = [source == .messages ? "Google accounts" : "Archive settings"]
        if source == .contacts { roles.append("Google Contacts") }
        if mcpVM.policy.local.contains(source) { roles.append("Local access allowed") }
        if mcpVM.policy.remote.contains(source) { roles.append("Cloud access allowed") }
        rows.append(
          HubRow(
            id: "mac/" + source.rawValue, scope: .mac, icon: source.systemImage,
            tint: source.tintColor, title: source.displayName,
            detail: roles.joined(separator: " · "),
            status: "Source", target: EditorTarget(.source, source.rawValue)))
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
        running: vm.googleServices[account.id] != nil)
    }
    rows += archiveRows()
    rows += assistantRows()
    return rows
  }

  private func googleRows(
    _ config: RelayConfig, id: String, name: String, connected: Bool,
    enabled: Bool, running: Bool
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
    if !flows {
      return [
        HubRow(
          id: prefix, scope: .google, icon: "envelope", tint: .blue, title: address,
          detail: label + config.sourceSummary, status: state, target: target)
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
          status: state, target: target, destination: address))
    }
    if config.enableContactEnrichmentSync {
      rows.append(
        HubRow(
          id: prefix + "/contacts", scope: .google, icon: "person.crop.circle",
          tint: .green, title: "Contacts",
          detail: label + "Google Contacts · Independent of chat filters",
          status: state, target: target, destination: address,
          twoWay: config.enableTwoWayContactSync))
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
      let reverse =
        primary && dest.kind == .immich && ImmichTwoWaySyncOptions(from: dest).anyEnabled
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
            status: dest.enabled ? "Enabled" : "Off", target: EditorTarget(.destinations, dest.id)))
        continue
      }
      for source in sources {
        let photo = source == .photos
        let role = photo ? (primary ? "Primary archive" : "Additional copy") : "Backup"
        let state = archiveState(source, dest: dest)
        rows.append(
          HubRow(
            id: "storage/" + dest.id + "/" + source.rawValue, scope: .archive,
            icon: dest.kind.systemImage, tint: dest.kind.tintColor, title: source.rawValue,
            detail: state == "Paused"
              ? "Open to resume the photo backup" : role + " · " + dest.kind.displayName,
            status: state,
            target: EditorTarget(.archiveFlows), destination: dest.name))
      }
      if reverse {
        rows.append(
          HubRow(
            id: "import/" + dest.id, scope: .archive, icon: "photo.stack",
            tint: .indigo, title: dest.name, detail: "Immich · Selected imports and changes",
            status: dest.enabled ? "Manual" : "Off", target: EditorTarget(.destinations, dest.id),
            destination: "Apple Photos"))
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
    if vm.multiConfig.activePrimary(for: source) == nil { return "Primary unavailable" }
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
          title: "Local access", detail: "Shared read permissions · " + names(policy.local),
          status: "Settings", target: EditorTarget(.localMCP)))
    }
    for detection in mcpVM.harnessDetections {
      let harness = detection.harness
      let installed = detection.status == .configured
      guard installed || mcpVM.receiptsByHarness[harness] != nil else { continue }
      let sources = names(policy.local)
      rows.append(
        HubRow(
          id: "local/" + harness.rawValue, scope: .local, icon: "desktopcomputer",
          tint: .indigo, title: flows ? sources : harness.displayName,
          detail: flows
            ? "Read on demand · Shared local permissions" : "Read on demand · " + sources,
          status: !installed ? "Check setup" : policy.local.isEmpty ? "Blocked" : "Configured",
          target: EditorTarget(.localMCP, harness.rawValue),
          destination: flows ? harness.displayName : nil))
    }
    if !flows {
      rows.append(
        HubRow(
          id: "cloud", scope: .cloud, icon: "lock.icloud", tint: .teal,
          title: "Cloud Bridge", detail: "Remote read permissions · " + names(policy.remote),
          status: cloudStatus, target: EditorTarget(.cloudBridge)))
    }
    for grant in mcpVM.grants where !grant.isRevoked && grant.revokedAt == nil {
      let allowed = grant.sources.intersection(policy.local).intersection(policy.remote)
      let expired = grant.expiresAt <= Date()
      let detail =
        "Read on demand · Expires " + grant.expiresAt.formatted(date: .abbreviated, time: .omitted)
      rows.append(
        HubRow(
          id: "cloud/" + grant.grantId, scope: .cloud, icon: "lock.icloud",
          tint: .teal, title: flows ? names(allowed) : grant.clientName,
          detail: flows ? detail : names(allowed) + " · " + detail,
          status: expired ? "Expired" : allowed.isEmpty ? "Blocked" : cloudStatus,
          target: EditorTarget(.cloudBridge, grant.grantId),
          destination: flows ? grant.clientName : nil))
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

struct GrantDetail: View {
  @ObservedObject var mcpVM: RelayMCPViewModel
  let id: String
  let manage: () -> Void
  @State private var confirming = false

  var body: some View {
    RelayPageContainer {
      if let grant = mcpVM.grants.first(where: {
        $0.grantId == id && !$0.isRevoked && $0.revokedAt == nil
      }) {
        RelayPageHeader(
          title: grant.clientName, subtitle: "Cloud Bridge · Expires " + grant.expiresAt.formatted()
        ) {
          Button("Revoke access…", role: .destructive) { confirming = true }.disabled(
            mcpVM.isCloudBusy)
        }
        .confirmationDialog("Revoke access for " + grant.clientName + "?", isPresented: $confirming)
        {
          Button("Revoke access", role: .destructive) { Task { await mcpVM.revokeGrant(grant) } }
        }
        RelayCard {
          Text(
            "This assistant can only request sources you approved. Your Mac and Cloud Bridge must also allow access."
          )
          ForEach(MCPSource.allCases.filter { grant.sources.contains($0) }, id: \.self) { source in
            HStack {
              Label(source.displayName, systemImage: source.systemImage)
              Spacer()
              Text(
                mcpVM.policy.local.contains(source) && mcpVM.policy.remote.contains(source)
                  ? "Allowed by policy" : "Blocked by settings")
            }
          }
        }
      } else {
        Text("This authorization is no longer available.")
      }
      Button("Manage shared Cloud Bridge permissions…", action: manage)
    }
  }
}
