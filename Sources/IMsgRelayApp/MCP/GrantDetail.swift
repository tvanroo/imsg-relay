import RelayMCP
import RelayReadModel
import SwiftUI

struct GrantDetail: View {
  @ObservedObject var mcpVM: RelayMCPViewModel
  let id: String
  let manage: () -> Void
  @State private var confirming = false
  @State private var renaming = false
  @State private var nickname = ""
  @State private var editing: AssistantTarget?

  var body: some View {
    RelayPageContainer {
      if let grant = mcpVM.grants.first(where: {
        $0.grantId == id && $0.deviceId == mcpVM.cloudState.deviceId && !$0.isRevoked
          && $0.revokedAt == nil
      }) {
        let access = mcpVM.assistantAccess(for: grant)
        RelayPageHeader(
          title: access.displayLabel,
          subtitle: "Cloud Bridge · " + access.dateLabel
        ) {
          if access.canEdit {
            Button("Rename…") {
              nickname = mcpVM.nickname(for: grant)
              renaming = true
            }
            .alert("Assistant name", isPresented: $renaming) {
              TextField("Optional name", text: $nickname)
              Button("Cancel", role: .cancel) {}
              Button("Save") { mcpVM.renameConnection(grant, to: nickname) }
                .disabled(nickname.count > 32 || nickname.utf8.count > 160)
            } message: {
              Text(
                "Flows and assistant messages use this name. Leave blank to restore the original name."
              )
            }
            Button("Revoke access…", role: .destructive) { confirming = true }
              .disabled(mcpVM.isCloudBusy)
          }
        }
        .confirmationDialog(
          "Revoke access for " + access.displayLabel + "?", isPresented: $confirming
        ) {
          Button("Revoke access", role: .destructive) { Task { await mcpVM.revokeGrant(grant) } }
        } message: {
          Text(
            "This connection will stop receiving results. Copies already saved elsewhere remain available."
          )
        }
        RelayCard(
          title: "Assistant permissions", subtitle: "These choices apply only to this connection."
        ) {
          AssistantReadBoundary()
          if let guidance = access.guidance {
            Label(guidance, systemImage: "info.circle")
              .fixedSize(horizontal: false, vertical: true)
          }
          if access.canEdit {
            Button("Edit access…") {
              editing = .remote(grant)
            }
            .buttonStyle(.borderedProminent).disabled(mcpVM.isCloudBusy)
            if !mcpVM.isTunnelConnected {
              Label(
                "Cloud Bridge is offline. Your choices apply when it reconnects.",
                systemImage: "icloud.slash")
            }
            ForEach(MCPSource.allCases, id: \.self) { source in
              HStack {
                Label(source.displayName, systemImage: source.systemImage)
                Spacer()
                Text(access.status(for: source)).foregroundStyle(.secondary)
              }
              .accessibilityElement(children: .combine)
            }
            if !grant.requestedSources.isDisjoint(with: [.photos, .immich]) {
              let previews = CloudPreviewStatus(
                approved: grant.allowsPhotoPreview, allowedOnMac: mcpVM.policy.photoPreviewAllowed)
              Text(previews.summary(for: access.allowed))
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
          }
        }
        if access.state == .expired {
          CloudPairingAndGrantsCard(mcpVM: mcpVM, showsHistory: false)
        }
      } else {
        Text(
          "This connection is no longer available. Open Cloud Bridge to connect the assistant again."
        )
      }
      if let error = mcpVM.cloudErrorMessage { Text(error).foregroundStyle(.orange) }
      HStack {
        Button("Refresh") { Task { await mcpVM.refreshCloudStatus() } }.disabled(mcpVM.isCloudBusy)
        Button("Manage Cloud Bridge…", action: manage)
      }
    }
    .sheet(item: $editing) { AssistantEditor(mcpVM: mcpVM, target: $0) }
  }
}

struct ConnectedAssistants: View {
  @ObservedObject var mcpVM: RelayMCPViewModel
  @State private var query = ""
  @State private var editing: AssistantTarget?

  var body: some View {
    RelayCard(
      title: "Connected assistants", subtitle: "Each connection has its own permissions.",
      systemImage: "person.2", tint: .teal
    ) {
      let now = Date()
      let connections = mcpVM.grants.compactMap { grant -> CloudAssistantAccess? in
        let access = mcpVM.assistantAccess(for: grant, at: now)
        return access.state == .unavailable ? nil : access
      }
      if connections.isEmpty {
        Text("No assistants paired with this Mac. After pairing, refresh to see your connections.")
          .foregroundStyle(.secondary)
      } else {
        if connections.count > 6 || !query.isEmpty {
          TextField("Find a connection or status", text: $query).textFieldStyle(.roundedBorder)
        }
        let matches = connections.filter { $0.matches(query) }
        if matches.isEmpty { Text("No matching connections.").foregroundStyle(.secondary) }
        LazyVStack(alignment: .leading, spacing: 12) {
          ForEach(matches, id: \.grant.grantId) { access in
            ConnectedAssistantRow(access: access, busy: mcpVM.isCloudBusy) {
              editing = .remote(access.grant)
            }
          }
        }
      }
      Button("Refresh connections") { Task { await mcpVM.refreshCloudStatus() } }
        .disabled(mcpVM.isCloudBusy)
    }
    .sheet(item: $editing) { AssistantEditor(mcpVM: mcpVM, target: $0) }
  }
}

private struct ConnectedAssistantRow: View {
  let access: CloudAssistantAccess
  let busy: Bool
  let edit: () -> Void

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack {
        summary.frame(minWidth: 300, alignment: .leading)
        Spacer()
        actions.fixedSize()
      }
      VStack(alignment: .leading, spacing: 6) {
        summary
        actions
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var summary: some View {
    VStack(alignment: .leading, spacing: 3) {
      Text(access.displayLabel).font(.headline).lineLimit(2)
        .truncationMode(.middle).help(access.displayLabel)
      Text(access.summary).font(.caption).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      if access.state == .missingSelection {
        RelayPill(text: "Missing selection", tint: .orange)
      }
    }
    .accessibilityElement(children: .combine)
  }

  private var actions: some View {
    HStack {
      if access.canEdit {
        Button("Edit access…", action: edit).disabled(busy)
          .accessibilityLabel("Edit access for " + access.displayLabel)
      }
      let title = access.canEdit ? "Details" : "Connect again…"
      NavigationLink(title, value: EditorTarget(.cloudBridge, access.grant.grantId))
        .accessibilityLabel(title + " for " + access.displayLabel)
    }
  }
}
