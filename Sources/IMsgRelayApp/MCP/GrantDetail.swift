import RelayMCP
import RelayReadModel
import SwiftUI

struct GrantDetail: View {
  @ObservedObject var mcpVM: RelayMCPViewModel
  let id: String
  let manage: () -> Void
  @State private var confirming = false
  @State private var editing: AssistantTarget?

  var body: some View {
    RelayPageContainer {
      if let grant = mcpVM.grants.first(where: {
        $0.grantId == id && !$0.isRevoked && $0.revokedAt == nil
      }) {
        RelayPageHeader(
          title: grant.connectionLabel,
          subtitle: "Cloud Bridge · Expires " + grant.expiresAt.formatted()
        ) {
          Button("Revoke access…", role: .destructive) { confirming = true }
            .disabled(mcpVM.isCloudBusy)
        }
        .confirmationDialog(
          "Revoke access for " + grant.connectionLabel + "?", isPresented: $confirming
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
          let allowed = mcpVM.effectiveCloudSources(for: grant)
          if mcpVM.needsReview(grant) {
            Label(
              grant.pendingApproval
                ? "This request needs review on your Mac."
                : "Permissions changed. Review the selected items again to restore any missing access.",
              systemImage: "hand.raised")
          }
          if !mcpVM.isTunnelConnected {
            Label(
              "The tunnel is offline. Review Cloud Bridge to reconnect.",
              systemImage: "icloud.slash")
          }
          ForEach(MCPSource.allCases, id: \.self) {
            source in
            HStack {
              Label(source.displayName, systemImage: source.systemImage)
              Spacer()
              Text(status(source, grant: grant, allowed: allowed)).foregroundStyle(.secondary)
            }
          }
          if !grant.requestedSources.isDisjoint(with: [.photos, .immich]) {
            let previews = CloudPreviewStatus(
              approved: grant.allowsPhotoPreview, allowedOnMac: mcpVM.policy.photoPreviewAllowed)
            Text(previews.summary(for: allowed))
              .font(.callout).foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
          Button("Review access…") { editing = .remote(grant) }
            .buttonStyle(.borderedProminent).disabled(
              mcpVM.isCloudBusy || grant.expiresAt <= Date())
        }
      } else {
        Text("This authorization is no longer available.")
      }
      if let error = mcpVM.cloudErrorMessage { Text(error).foregroundStyle(.orange) }
      HStack {
        Button("Refresh") { Task { await mcpVM.refreshCloudStatus() } }.disabled(mcpVM.isCloudBusy)
        Button("Manage Cloud Bridge…", action: manage)
      }
    }
    .sheet(item: $editing) { AssistantEditor(mcpVM: mcpVM, target: $0) }
  }

  private func status(_ source: MCPSource, grant: CloudAuthorizedGrant, allowed: Set<MCPSource>)
    -> String
  {
    guard LiveScopedReaders.isSupportedInBuild(source) else { return "Unavailable in this version" }
    guard mcpVM.policy.local.contains(source) else { return "Off on this Mac" }
    guard mcpVM.policy.remote.contains(source) else { return "Off in Cloud Bridge" }
    guard allowed.contains(source) else {
      return grant.pendingApproval && grant.requestedSources.contains(source) ? "Pending" : "Off"
    }
    guard let selection = mcpVM.policy.effectiveSelection(for: grant.caller, source: source) else {
      return "Allowed"
    }
    let level = selection.canReadContent ? "Full content" : "Search only"
    return "\(level) · \(selection.resourceIDs.count) selected"
  }
}

struct ConnectedAssistants: View {
  @ObservedObject var mcpVM: RelayMCPViewModel
  @State private var query = ""
  @State private var editing: AssistantTarget?

  var body: some View {
    RelayCard(
      title: "Connected assistants", subtitle: "Review each OAuth or direct connection separately.",
      systemImage: "person.2", tint: .teal
    ) {
      if mcpVM.grants.isEmpty {
        Text("No assistants paired with this Mac. After pairing, refresh to review a new request.")
          .foregroundStyle(.secondary)
      } else {
        if mcpVM.grants.count > 6 || !query.isEmpty {
          TextField("Find a connection", text: $query).textFieldStyle(.roundedBorder)
        }
        let matches = mcpVM.grants.filter {
          query.isEmpty || $0.connectionLabel.localizedCaseInsensitiveContains(query)
        }
        if matches.isEmpty { Text("No matching connections.").foregroundStyle(.secondary) }
        LazyVStack(alignment: .leading, spacing: 12) {
          ForEach(matches, id: \.grantId) { grant in
            HStack {
              VStack(alignment: .leading, spacing: 3) {
                Text(grant.connectionLabel).font(.headline).lineLimit(2).help(grant.connectionLabel)
                let count = mcpVM.effectiveCloudSources(for: grant).count
                Text(
                  "\(count) allowed · Expires \(grant.expiresAt.formatted(date: .abbreviated, time: .omitted))"
                )
                .font(.caption).foregroundStyle(.secondary)
                if mcpVM.needsReview(grant) { RelayPill(text: "Awaiting review", tint: .orange) }
              }
              Spacer()
              Button("Edit access…") { editing = .remote(grant) }
                .disabled(mcpVM.isCloudBusy || grant.expiresAt <= Date())
                .accessibilityLabel("Edit access for \(grant.connectionLabel)")
              NavigationLink("Details", value: EditorTarget(.cloudBridge, grant.grantId))
                .accessibilityLabel("Connection details for \(grant.connectionLabel)")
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
