import RelayMCP
import RelayReadModel
import SwiftUI

/// The next direct connection uses these choices. They also seed the editable Mac approval for OAuth.
struct DirectPairingDraft: Equatable {
  private(set) var access = CloudDirectAccess(sources: [], preview: false)
  private(set) var startingPoint: AssistantPermissionPreset?

  // Presets are snapshots. Raising a Mac limit later never widens this draft.
  private static func permissions(
    for preset: AssistantPermissionPreset, in policy: MCPPolicySnapshot
  ) -> CloudDirectAccess {
    let sources = eligible(policy)
    let hasLibrary = !sources.isDisjoint(with: [.photos, .immich])
    return CloudDirectAccess(
      sources: sources,
      preview: preset.allowsPreviews && hasLibrary && policy.photoPreviewAllowed,
      assistantSend: preset.allowsSending, assistantReceive: preset.allowsReceiving)
  }

  mutating func apply(_ preset: AssistantPermissionPreset, in policy: MCPPolicySnapshot) {
    startingPoint = preset
    access = Self.permissions(for: preset, in: policy)
  }

  mutating func customize() {
    startingPoint = nil
  }

  func selectedPreset(in policy: MCPPolicySnapshot) -> AssistantPermissionPreset? {
    guard let startingPoint, access == Self.permissions(for: startingPoint, in: policy)
    else { return nil }
    return startingPoint
  }

  func isCustomized(in policy: MCPPolicySnapshot) -> Bool {
    selectedPreset(in: policy) == nil && self != DirectPairingDraft()
  }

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
    let reads = names.isEmpty ? "No sources shared" : "Can read " + names.joined(separator: ", ")
    return reads + (access.preview ? " · Previews may include location" : "")
      + (access.assistantSend ? " · Share assistant notes and prepare drafts" : "")
      + (access.assistantReceive ? " · Receive and acknowledge assistant messages" : "")
  }

  mutating func finishCopy() -> String {
    let receipt = summary
    self = DirectPairingDraft()
    return receipt
  }

  var allowsMail: Bool { access.assistantSend || access.assistantReceive }

  mutating func mail(send: Bool, receive: Bool) {
    access = CloudDirectAccess(
      sources: access.sources, preview: access.preview, assistantSend: send,
      assistantReceive: receive)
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
      sources: access.sources, preview: enabled && policy.photoPreviewAllowed && includesLibrary,
      assistantSend: access.assistantSend, assistantReceive: access.assistantReceive)
  }

  private mutating func replace(_ sources: Set<MCPSource>, in policy: MCPPolicySnapshot) {
    let sameLibraries = sources.symmetricDifference(access.sources).isDisjoint(with: [
      .photos, .immich,
    ])
    access = CloudDirectAccess(
      sources: sources, preview: access.preview && sameLibraries && policy.photoPreviewAllowed,
      assistantSend: access.assistantSend, assistantReceive: access.assistantReceive)
  }
}

struct DirectPairingPicker: View {
  let policy: MCPPolicySnapshot
  @Binding var draft: DirectPairingDraft
  @Binding var expanded: Bool

  private var preset: Binding<AssistantPermissionPreset?> {
    Binding(
      get: { draft.selectedPreset(in: policy) },
      set: { selection in
        if let selection {
          draft.apply(selection, in: policy)
          expanded = false
        } else {
          draft.customize()
          expanded = true
        }
      })
  }

  var body: some View {
    let custom = draft.isCustomized(in: policy)
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text("Connection permissions").font(.headline)
        Spacer()
        if draft != DirectPairingDraft() {
          Button("Clear") { draft = DirectPairingDraft() }
            .accessibilityLabel("Clear all permissions for this connection")
            .controlSize(.small)
        }
      }
      AssistantPermissionPresetPicker(
        selection: preset,
        emptyTitle: custom ? "Custom" : (draft.startingPoint == nil ? "Choose access" : "Customize")
      )
      Text("Direct setup · " + draft.summary).font(.callout).foregroundStyle(.secondary)
      if DirectPairingDraft.eligible(policy).isEmpty {
        Text("No sources are available for direct setup. You can still allow assistant messages.")
          .font(.caption).foregroundStyle(.secondary)
      }
      DisclosureGroup(isExpanded: $expanded) {
        exceptions
      } label: {
        Text(custom ? "Customize · Changed" : "Customize")
      }
      Text(
        "In Flows, enable a separate route for each assistant or for Drafts on this Mac. "
          + "Only you can choose a recipient and press Send in Messages or Mail. "
          + "For browser setup, review the final sources on this Mac."
      )
      .font(.caption).foregroundStyle(.secondary)
    }
    .fixedSize(horizontal: false, vertical: true)
  }

  private var exceptions: some View {
    let eligible = DirectPairingDraft.eligible(policy)
    return VStack(alignment: .leading, spacing: 9) {
      if !eligible.isEmpty {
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
        if draft.includesLibrary { preview }
        Divider()
      }
      Text("Assistant messages").font(.headline)
      Toggle(
        "Share assistant notes and prepare drafts",
        isOn: Binding(
          get: { draft.access.assistantSend },
          set: { draft.mail(send: $0, receive: draft.access.assistantReceive) }))
      Toggle(
        "Receive and acknowledge messages",
        isOn: Binding(
          get: { draft.access.assistantReceive },
          set: { draft.mail(send: draft.access.assistantSend, receive: $0) }))
      Text("These settings don’t affect normal chat replies.")
        .font(.caption).foregroundStyle(.secondary)
    }
    .toggleStyle(.checkbox)
    .padding(.vertical, 8)
  }

  @ViewBuilder private var preview: some View {
    Divider()
    if policy.photoPreviewAllowed {
      Toggle(
        "Include image previews",
        isOn: Binding(
          get: { draft.access.preview },
          set: { draft.allowPreview($0, in: policy) }))
      Text("Previews may include location. Changing this choice later requires a new connection.")
        .font(.caption).foregroundStyle(.secondary)
    } else {
      Text("Image previews are off in Cloud permissions.")
        .font(.caption).foregroundStyle(.secondary)
    }
  }
}
