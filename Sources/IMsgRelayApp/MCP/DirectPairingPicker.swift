import RelayMCP
import RelayReadModel
import SwiftUI

/// Only the next direct connection uses this draft. Browser consent and paired clients are separate.
struct DirectPairingDraft: Equatable {
  private(set) var access = CloudDirectAccess(sources: [], preview: false)

  static func limitsChanged(from old: MCPPolicySnapshot, to new: MCPPolicySnapshot) -> Bool {
    old.remote != new.remote || old.remoteContentSources != new.remoteContentSources
      || old.photoPreviewAllowed != new.photoPreviewAllowed
      || old.supportedRemoteSources != new.supportedRemoteSources
  }

  static func eligible(_ policy: MCPPolicySnapshot) -> Set<MCPSource> {
    policy.supportedRemoteSources.filter { !$0.isExpanded }
  }

  var includesLibrary: Bool { !access.sources.isDisjoint(with: [.photos, .immich]) }

  var summary: String {
    let names = MCPSource.allCases.filter(access.sources.contains).map(\.displayName)
    guard !names.isEmpty else { return "No sources shared" }
    return "Read only · " + names.joined(separator: ", ")
      + (access.preview ? " · Previews may include location" : "")
  }

  mutating func reconcile(_ policy: MCPPolicySnapshot) {
    replace(access.sources.intersection(Self.eligible(policy)), in: policy)
  }

  mutating func selectAll(_ enabled: Bool, in policy: MCPPolicySnapshot) {
    replace(enabled ? Self.eligible(policy) : [], in: policy)
  }

  mutating func select(_ source: MCPSource, enabled: Bool, in policy: MCPPolicySnapshot) {
    var next = access.sources.intersection(Self.eligible(policy))
    if enabled && Self.eligible(policy).contains(source) {
      next.insert(source)
    } else {
      next.remove(source)
    }
    replace(next, in: policy)
  }

  mutating func allowPreview(_ enabled: Bool, in policy: MCPPolicySnapshot) {
    reconcile(policy)
    access = CloudDirectAccess(
      sources: access.sources, preview: enabled && policy.photoPreviewAllowed && includesLibrary)
  }

  private mutating func replace(_ sources: Set<MCPSource>, in policy: MCPPolicySnapshot) {
    let sameLibraries = sources.symmetricDifference(access.sources).isDisjoint(with: [
      .photos, .immich,
    ])
    access = CloudDirectAccess(
      sources: sources, preview: access.preview && sameLibraries && policy.photoPreviewAllowed)
  }
}

struct DirectPairingPicker: View {
  let policy: MCPPolicySnapshot
  @Binding var draft: DirectPairingDraft
  @Binding var expanded: Bool
  let preparingNext: Bool

  var body: some View {
    let eligible = DirectPairingDraft.eligible(policy)
    VStack(alignment: .leading, spacing: 6) {
      if !eligible.isEmpty {
        DisclosureGroup(isExpanded: $expanded) {
          VStack(alignment: .leading, spacing: 9) {
            Toggle(
              "Enable all reads",
              isOn: Binding(
                get: { draft.access.sources == eligible },
                set: { draft.selectAll($0, in: policy) }))
            Divider()
            ForEach(MCPSource.allCases.filter(eligible.contains), id: \.self) { source in
              Toggle(
                source.displayName,
                isOn: Binding(
                  get: { draft.access.sources.contains(source) },
                  set: { draft.select(source, enabled: $0, in: policy) }))
            }
            if draft.includesLibrary {
              Divider()
              if policy.photoPreviewAllowed {
                Toggle(
                  "Include image previews",
                  isOn: Binding(
                    get: { draft.access.preview },
                    set: { draft.allowPreview($0, in: policy) }))
                Text(
                  "Previews can show location. Changing this choice later requires a new connection."
                )
                .font(.caption).foregroundStyle(.secondary)
              } else {
                Text("Image previews are off in Cloud permissions.")
                  .font(.caption).foregroundStyle(.secondary)
              }
            }
          }
          .toggleStyle(.checkbox)
          .padding(.vertical, 8)
        } label: {
          VStack(alignment: .leading, spacing: 3) {
            Text(preparingNext ? "Direct access for next prompt" : "Direct access").font(.headline)
            Text(draft.summary).font(.callout).foregroundStyle(.secondary)
          }
        }
      }
      Text(
        (eligible.isEmpty
          ? "Direct setup starts with no sources. Choose Edit access in Connected assistants after setup."
          : "Choose sources now or later in Connected assistants. Direct access is read only.")
          + " Browser setup asks separately."
      )
      .font(.callout).foregroundStyle(.secondary)
    }
    .fixedSize(horizontal: false, vertical: true)
  }
}
