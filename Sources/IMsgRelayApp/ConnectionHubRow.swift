import IMsgRelayCore
import RelayCore
import SwiftUI

struct RouteEditorSelection: Identifiable, Hashable {
  let endpoint: CopyEndpoint
  let route: CopyRoute?

  var id: Self { self }
}

enum HubScope: String, CaseIterable {
  case all = "All"
  case phones = "Phones"
  case mac = "This Mac"
  case google = "Google"
  case archive = "Storage"
  case local = "Local MCP"
  case cloud = "Cloud"
  case assistants = "Assistant messages"
}

/// IDs are namespaced by connection type. Names can change or repeat.
struct HubRow: Identifiable {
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
  var route: CopyRoute?
  var opensRoutes = false
  var guidance: String?

  func matches(_ search: String) -> Bool {
    let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !query.isEmpty else { return true }
    return [title, destination ?? "", scope.rawValue, detail, status, guidance ?? ""]
      .joined(separator: " ")
      .localizedCaseInsensitiveContains(query)
  }
}

extension HubRow {
  static func localAssistant(
    id: String, name: String, installed: Bool, sources: String?, flows: Bool,
    messaging: Bool = false
  ) -> Self {
    let showRoute = flows && sources != nil
    return Self(
      id: "local/" + id, scope: .local, icon: "desktopcomputer", tint: .indigo,
      title: showRoute ? (sources ?? name) : name,
      detail: [
        "Local MCP", sources.map { flows ? "Source access" : "Can read " + $0 } ?? "No read access",
        messaging ? "Assistant messaging" : nil,
      ].compactMap { $0 }.joined(separator: " · "),
      status: !installed ? "Check setup" : sources == nil && !messaging ? "Blocked" : "Configured",
      target: EditorTarget(.localMCP, id), destination: showRoute ? name : nil)
  }

  static func cloudAssistant(
    _ access: CloudAssistantAccess, sources: String, bridge: String, flows: Bool
  ) -> Self {
    let grant = access.grant
    let showRoute = flows && !access.allowed.isEmpty
    let paired = access.messagingLabel.map { $0 + " · " } ?? ""
    let detail =
      access.allowed.isEmpty
      ? (paired.isEmpty ? access.summary : paired + "No sources shared · " + access.dateLabel)
      : (flows ? "Source access · " : "Can read " + sources + " · ") + paired + access.dateLabel
    return Self(
      id: "cloud/" + grant.grantId, scope: .cloud, icon: "lock.icloud", tint: .teal,
      title: showRoute ? sources : access.displayLabel, detail: "Cloud Bridge · " + detail,
      status: access.badge(bridge: bridge), target: EditorTarget(.cloudBridge, grant.grantId),
      destination: showRoute ? access.displayLabel : nil, guidance: access.guidance)
  }
}

struct HubRowView: View {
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
        tint: ["Running", "Connected", "Enabled", "On"].contains(row.status) ? .green : .secondary)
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

extension MultiRelayConfig {
  func storageLabel(_ storage: DestinationConfig) -> String {
    let matches = destinations.filter {
      $0.id != storage.id && $0.name.localizedCaseInsensitiveCompare(storage.name) == .orderedSame
    }
    guard !matches.isEmpty else { return storage.name }
    // Legacy IDs may share the first eight characters. Extend only as far as needed.
    var length = 8
    while length < storage.id.count
      && matches.contains(where: {
        $0.id.prefix(length) == storage.id.prefix(length)
      })
    {
      length += 1
    }
    return storage.name + " · " + storage.id.prefix(length)
  }

  func hasCompatiblePrimary(for source: ArchiveSource) -> Bool {
    guard let id = primaryID(for: source) else { return false }
    return destinations.contains { $0.id == id && source.accepts($0.kind) }
  }

  func archiveIssues(
    for source: ArchiveSource, storage: DestinationConfig, backupPaused: Bool, canReadPhotos: Bool
  ) -> [String] {
    var issues = storage.enabled ? [] : ["Enable this storage connection."]
    guard routes(source, to: storage.id) else { return issues }
    if !isEnabled(source) { issues.append("Enable this source in Archive flows.") }
    // A blocked primary can coexist with a working secondary. Only its identity and kind matter.
    if !hasCompatiblePrimary(for: source) {
      issues.append("Choose compatible primary storage in Archive flows.")
    }
    if source == .photos {
      if backupPaused { issues.append("Resume the photo backup in Archive flows.") }
      if !canReadPhotos { issues.append("Allow Photos access in Archive flows.") }
    }
    return issues
  }

  func googleIssues(
    for route: CopyRoute, enabled: Bool, connected: Bool, settings: RelayConfig
  ) -> [String] {
    var issues = [String]()
    if !messagesGmailEnabled { issues.append(GoogleSync.recovery) }
    if !enabled {
      if route.to == .google("primary") || route.from == .google("primary") {
        if route.from != .voicemail { issues.append("Choose Resume Primary in Backfill & Logs.") }
      } else {
        issues.append("Choose Enable in this Google account.")
      }
    }
    if !connected { issues.append("Sign in to this Google account.") }
    if settings.dryRun { issues.append("Turn off Dry run to deliver copies.") }
    if route.from == .voicemail {
      if let issue = settings.voicemailLabelIssue { issues.append(issue) }
      if let issue = settings.voicemailTransportIssue(primary: route.to == .google("primary")) {
        issues.append(issue)
      }
    }
    if routePolicy.requiresContactExport(route) {
      issues.append(
        "Two-way sync also needs Contacts → Google. Check permissions or resume that route.")
    }
    return issues
  }
}

extension CopyRoutePolicy {
  func needsPermissionReview(_ route: CopyRoute) -> Bool {
    blockers(for: route).contains { reason in
      switch reason {
      case .readDisabled, .writeDisabled, .sourceRefusal, .destinationRefusal: true
      case .incompatible, .paused: false
      }
    }
  }

  func requiresContactExport(_ route: CopyRoute) -> Bool {
    route.from == .google("primary") && route.to == .contacts
      && !permits(from: .contacts, to: route.from)
  }

  func restrictionStatus(for route: CopyRoute, issues: [String]) -> String? {
    let reasons = blockers(for: route)
    if requiresContactExport(route) { return "Blocked" }
    guard !reasons.isEmpty else { return nil }
    return reasons == [.paused] && issues.isEmpty ? "Paused" : "Blocked"
  }
}
