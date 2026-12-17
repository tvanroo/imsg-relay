import AppKit
import RelayMCP
import RelayReadModel
import SwiftUI

enum SourceGroup: String, CaseIterable {
  case communication = "Communication"
  case media = "Photos and audio"
  case reading = "Reading and browsing"
  case files = "Notes and files"

  var sources: [MCPSource] {
    switch self {
    case .communication: [.messages, .callHistory, .whatsapp, .mail, .contacts]
    case .media: [.photos, .immich, .voiceMemos, .podcasts]
    case .reading: [.safari, .books]
    case .files: [.notes, .folders]
    }
  }
}

enum SourceAccess: Int, CaseIterable, Comparable {
  case off, search, full

  static func < (lhs: SourceAccess, rhs: SourceAccess) -> Bool { lhs.rawValue < rhs.rawValue }
  var title: String {
    switch self {
    case .off: "Off"
    case .search: "Search only"
    case .full: "Full content"
    }
  }
}

extension RelayMCPViewModel {
  func accessLimit(_ source: MCPSource, remote: Bool) -> SourceAccess {
    guard policy.local.contains(source), !remote || policy.remote.contains(source) else {
      return .off
    }
    guard source.isExpanded else { return .full }
    return policy.localContentSources.contains(source)
      && (!remote || policy.remoteContentSources.contains(source)) ? .full : .search
  }

  func setLimit(_ level: SourceAccess, source: MCPSource, remote: Bool) {
    guard !remote || !trialShutdownRequired else { return }
    guard level == .off || LiveScopedReaders.isSupportedInBuild(source) else { return }
    guard source.isExpanded, !remote || level <= accessLimit(source, remote: false) else { return }
    do {
      policy = try policyStore.update { snapshot in
        if !remote {
          if level == .off { snapshot.local.remove(source) } else { snapshot.local.insert(source) }
          if level == .full {
            snapshot.localContentSources.insert(source)
          } else {
            snapshot.localContentSources.remove(source)
          }
        }
        if remote && level != .off { snapshot.remote.insert(source) }
        if level == .off { snapshot.remote.remove(source) }
        if remote && level == .full {
          snapshot.remoteContentSources.insert(source)
        } else if level != .full {
          snapshot.remoteContentSources.remove(source)
        }
      }
      mcpErrorMessage = nil
      refreshKeepAwakeConditions()
      Task {
        await pushPolicyVersionToTunnel(policy.policyVersion)
        await syncRemotePolicyIfBound()
      }
    } catch {
      mcpErrorMessage =
        "Couldn’t save the change. The previous permissions still apply. Check available space and retry."
    }
  }
}

struct SourceAccessGroups: View {
  @ObservedObject var vm: RelayViewModel
  @ObservedObject var mcpVM: RelayMCPViewModel
  var remote = false
  var checksOnly = false

  var body: some View {
    if !checksOnly {
      SourceBulkAccessControl(mcpVM: mcpVM, remote: remote)
    }
    SourceBulkCheckView(mcpVM: mcpVM, sources: Set(MCPSource.allCases), relayVM: vm)
    Divider()
    ForEach(SourceGroup.allCases, id: \.self) { group in
      let available = group.sources.filter(LiveScopedReaders.isSupportedInBuild)
      let enabled = available.filter { mcpVM.accessLimit($0, remote: remote) != .off }.count
      HStack {
        Text(group.rawValue).font(.headline)
        Spacer()
        if !checksOnly {
          Text("\(enabled) of \(available.count) enabled").foregroundStyle(.secondary)
        }
      }
      .accessibilityElement(children: .combine)
      .accessibilityAddTraits(.isHeader)
      ForEach(group.sources, id: \.self) { source in
        SourceAccessRow(
          source: source, vm: vm, mcpVM: mcpVM, remote: remote, checksOnly: checksOnly)
      }
      if group != .files { Divider() }
    }
  }
}

struct SourceAccessRow: View {
  let source: MCPSource
  @ObservedObject var vm: RelayViewModel
  @ObservedObject var mcpVM: RelayMCPViewModel
  var remote = false
  var checksOnly = false
  @State private var expanded = false

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 10) {
        Button {
          expanded.toggle()
        } label: {
          HStack(spacing: 8) {
            Image(systemName: expanded ? "chevron.down" : "chevron.right")
              .font(.caption).frame(width: 10)
            RelayIconBadge(systemImage: source.systemImage, tint: source.tintColor, size: 26)
            VStack(alignment: .leading, spacing: 2) {
              Text(source.displayName).font(.body.weight(.medium))
              Text(status).font(.caption).foregroundStyle(.secondary)
            }
          }
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(source.displayName), \(status)")
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
        .accessibilityHint("Show setup checks and permissions")
        Spacer(minLength: 4)
        if !checksOnly {
          SourceAccessControl(mcpVM: mcpVM, source: source, remote: remote)
        }
      }
      if expanded, !LiveScopedReaders.isSupportedInBuild(source) {
        Text(
          mcpVM.accessLimit(source, remote: remote) == .off
            ? "No changes to your Mac permissions are needed."
            : "Saved access is inactive. Turn it off to remove the permission."
        ).font(.callout).foregroundStyle(.secondary)
      } else if expanded {
        Text(source.descriptionText).font(.callout).foregroundStyle(.secondary)
        if source == .folders && !remote { FolderAccessView(mcpVM: mcpVM) }
        if remote && (source == .folders || !mcpVM.policy.local.contains(source)) {
          NavigationLink(
            source == .folders ? "Manage folders on this Mac" : "Review Mac access",
            value: EditorTarget(.source, source.rawValue))
        }
        SourceReadinessView(mcpVM: mcpVM, relayVM: vm, source: source, remote: remote)
      }
    }
    .padding(.vertical, 3)
  }

  private var status: String {
    if !LiveScopedReaders.isSupportedInBuild(source) { return "Unavailable in this version" }
    let summary = mcpVM.sourceReadiness[source]?.summary
    if remote && !mcpVM.policy.local.contains(source) {
      return summary.map { "Off on this Mac · \($0)" } ?? "Off on this Mac"
    }
    if let summary { return summary }
    if source == .folders && mcpVM.policy.folderBookmarks.isEmpty {
      return "Choose folders on this Mac"
    }
    if mcpVM.tccStatuses[source] == .denied { return "Check access" }
    return "Check setup"
  }
}

struct SourceAccessControl: View {
  @ObservedObject var mcpVM: RelayMCPViewModel
  let source: MCPSource
  let remote: Bool

  var body: some View {
    let maximum = remote ? mcpVM.accessLimit(source, remote: false) : SourceAccess.full
    let label = source.displayName + (remote ? " in Cloud Bridge" : " on this Mac")
    if !LiveScopedReaders.isSupportedInBuild(source) {
      if mcpVM.accessLimit(source, remote: remote) != .off {
        Button("Turn off") { mcpVM.setLimit(.off, source: source, remote: remote) }
          .disabled(mcpVM.isCloudBusy)
          .accessibilityLabel("Turn off saved access to " + label)
      } else {
        Text("Off").foregroundStyle(.secondary)
      }
    } else if source.isExpanded {
      Picker(
        label,
        selection: Binding(
          get: { mcpVM.accessLimit(source, remote: remote) },
          set: { mcpVM.setLimit($0, source: source, remote: remote) }
        )
      ) {
        ForEach(SourceAccess.allCases.filter { $0 <= maximum }, id: \.self) { level in
          Text(level.title).tag(level)
        }
      }
      .labelsHidden().accessibilityLabel(label)
      .frame(width: 132).disabled(maximum == .off || mcpVM.isCloudBusy)
    } else {
      Toggle(
        label,
        isOn: Binding(
          get: { mcpVM.accessLimit(source, remote: remote) != .off },
          set: { enabled in
            if remote {
              mcpVM.setRemoteSource(source, enabled: enabled)
            } else {
              mcpVM.setLocalSource(source, enabled: enabled)
            }
          }
        )
      )
      .labelsHidden().toggleStyle(.switch).accessibilityLabel(label)
      .disabled(maximum == .off || mcpVM.isCloudBusy)
    }
  }
}
