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
    let reads = names.isEmpty ? "No sources shared" : "Read only · " + names.joined(separator: ", ")
    return reads + (access.preview ? " · Previews may include location" : "")
      + (access.assistantSend ? " · Send to assistants" : "")
      + (access.assistantReceive ? " · Receive from assistants" : "")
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

  var body: some View {
    let eligible = DirectPairingDraft.eligible(policy)
    VStack(alignment: .leading, spacing: 6) {
      DisclosureGroup(isExpanded: $expanded) {
        VStack(alignment: .leading, spacing: 9) {
          if !eligible.isEmpty {
            Toggle(
              "Enable all reads",
              isOn: Binding(
                get: { draft.access.sources == eligible },
                set: { draft.selectAll($0, in: policy) }))
            Divider()
          }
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
          Divider()
          Text("Assistant messages").font(.headline)
          Toggle(
            "Send to other assistants",
            isOn: Binding(
              get: { draft.access.assistantSend },
              set: { draft.mail(send: $0, receive: draft.access.assistantReceive) }))
          Toggle(
            "Receive from other assistants",
            isOn: Binding(
              get: { draft.access.assistantReceive },
              set: { draft.mail(send: draft.access.assistantSend, receive: $0) }))
          Text(
            "After pairing, choose who can exchange text in Flows. This never sends an iMessage or SMS."
          )
          .font(.caption).foregroundStyle(.secondary)
        }
        .toggleStyle(.checkbox)
        .padding(.vertical, 8)
      } label: {
        VStack(alignment: .leading, spacing: 3) {
          Text("Connection permissions").font(.headline)
          Text(draft.summary).font(.callout).foregroundStyle(.secondary)
        }
      }
      Text(
        "These choices apply to secure client exchange. Browser setup asks separately."
      )
      .font(.callout).foregroundStyle(.secondary)
    }
    .fixedSize(horizontal: false, vertical: true)
  }
}
