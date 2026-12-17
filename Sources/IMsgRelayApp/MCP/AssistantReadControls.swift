import RelayReadModel
import SwiftUI

struct AssistantReadBoundary: View {
  var body: some View {
    VStack(alignment: .leading, spacing: 5) {
      HStack(spacing: 18) {
        Label("Read only", systemImage: "eye")
        Label("No changes to Mac data", systemImage: "lock")
          .foregroundStyle(.secondary)
      }.font(.headline)
      Text(
        "Even with Full content, the assistant can’t text your contacts, edit or delete your data. "
          + "You control notes between assistants separately in Flows."
      )
      .font(.callout).foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
    }
    .accessibilityElement(children: .combine)
  }
}

extension AssistantDraft {
  mutating func chooseIndividualAccess(_ enabled: Bool, saved: Self) {
    guard !saved.individualLocalAccess else { return }
    individualLocalAccess = enabled
    if !enabled {
      legacy = saved.legacy
      localPreviews = saved.localPreviews
    }
  }

  mutating func changeRead(_ enabled: Bool, source: MCPSource, local: Bool) {
    guard !source.isExpanded else { return }
    if local { individualLocalAccess = true }
    if enabled {
      legacy.insert(source)
    } else {
      legacy.remove(source)
      localPreviews.remove(source)
    }
  }

  mutating func changeLocalPreview(_ enabled: Bool, source: MCPSource) {
    guard legacy.contains(source), source == .photos || source == .immich else { return }
    individualLocalAccess = true
    if enabled { localPreviews.insert(source) } else { localPreviews.remove(source) }
  }

  func needsLocalConfirmation(saved: Self) -> Bool {
    !saved.individualLocalAccess && (individualLocalAccess || legacy != saved.legacy)
  }
}

struct LocalAccessChoice: View {
  @Binding var draft: AssistantDraft
  let saved: AssistantDraft

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Toggle(
        "Separate access by assistant",
        isOn: Binding(
          get: { draft.individualLocalAccess },
          set: { draft.chooseIndividualAccess($0, saved: saved) }
        )
      ).toggleStyle(.switch)
      Text(
        draft.individualLocalAccess
          ? "After saving, older local connections need their own setup. New connections start off."
          : "Some sources are shared on this Mac. Change a shared source here to set separate access."
      )
      .font(.callout).foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
    }
  }
}

/// A paired cloud assistant may already hold the preview scope. A library switch
/// controls its reads, including previews within that scope.
struct CloudPreviewStatus {
  let approved: Bool
  let allowedOnMac: Bool

  func libraries(in sources: Set<MCPSource>) -> [MCPSource] {
    guard approved && allowedOnMac else { return [] }
    return [MCPSource.photos, .immich].filter(sources.contains)
  }

  func summary(for sources: Set<MCPSource>) -> String {
    guard approved else { return "Image previews are off for this connection." }
    guard allowedOnMac else { return "Image previews are off in Cloud permissions." }
    let names = libraries(in: sources).map(\.displayName)
    guard !names.isEmpty else { return "Image previews are off. No photo library is shared." }
    return "Image previews are on for " + names.joined(separator: " and ")
      + ". Images can include location."
  }

  func hint(for source: MCPSource, enabled: Bool) -> String? {
    guard source == .photos || source == .immich else { return nil }
    guard approved && allowedOnMac else { return summary(for: []) }
    return enabled
      ? "Includes image previews, which may show location."
      : "Turning this on also allows image previews, which may show location."
  }
}

struct AssistantReadRow: View {
  let source: MCPSource
  let local: Bool
  let requested: Bool
  let available: Bool
  @Binding var draft: AssistantDraft

  var cloudPreviews: CloudPreviewStatus? = nil

  var body: some View {
    let shared = local && !draft.individualLocalAccess
    let enabled = draft.legacy.contains(source)
    let canRaise = local && LiveScopedReaders.isSupportedInBuild(source)
    VStack(alignment: .leading, spacing: 3) {
      HStack {
        Label(source.displayName, systemImage: source.systemImage)
        Spacer()
        if shared && enabled {
          Text("Shared").font(.callout).foregroundStyle(.secondary)
        }
        Toggle(
          "Read " + source.displayName,
          isOn: Binding(
            get: { draft.legacy.contains(source) },
            set: { draft.changeRead($0, source: source, local: local) })
        )
        .labelsHidden().toggleStyle(.switch)
        .accessibilityLabel("Read " + source.displayName)
        .accessibilityHint(
          shared
            ? "Changing this sets separate access for local assistants."
            : "Applies to this connection."
        )
        .disabled((!requested || (!available && !canRaise)) && !enabled)
      }
      if !local && requested && available,
        let hint = cloudPreviews?.hint(for: source, enabled: enabled)
      {
        Text(hint).font(.caption).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      if local && enabled && (source == .photos || source == .immich) {
        Toggle(
          "Include image previews",
          isOn: Binding(
            get: { draft.localPreviews.contains(source) },
            set: { draft.changeLocalPreview($0, source: source) })
        )
        .accessibilityLabel("Include image previews from " + source.displayName)
        .accessibilityHint("Previews can include location details.")
        .padding(.leading, 24)
        Text("Previews can include where a photo was taken.")
          .font(.caption).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.leading, 24)
      }
      if !available && canRaise && requested {
        Text(
          enabled
            ? "Saving also enables this source on this Mac. Other assistants still need approval."
            : "Off on this Mac. Turn on here to allow this assistant to read it."
        )
        .font(.caption).foregroundStyle(.secondary)
      } else if !requested || !available {
        Text(
          !requested
            ? "This assistant hasn’t requested access."
            : local ? "Off in Access on this Mac." : "Off on this Mac or in Cloud Bridge."
        )
        .font(.caption).foregroundStyle(.secondary)
      }
    }
  }
}

struct AssistantBulkAccess: View {
  let target: AssistantTarget
  let original: MCPPolicySnapshot
  @ObservedObject var mcpVM: RelayMCPViewModel
  @Binding var draft: AssistantDraft

  var body: some View {
    var available = draft
    if target.grant == nil { available.individualLocalAccess = true }
    let eligible = available.bulkSources(grant: target.grant, policy: original)
    let allOn = !eligible.isEmpty && eligible.isSubset(of: draft.enabled)
    let canDisable = !draft.enabled.isEmpty
    let previews = CloudPreviewStatus(
      approved: target.grant?.allowsPhotoPreview == true, allowedOnMac: original.photoPreviewAllowed
    )
    let libraries = previews.libraries(in: eligible).map(\.displayName)
    return VStack(alignment: .leading, spacing: 6) {
      HStack {
        Toggle(
          libraries.isEmpty ? "Enable all reads" : "Enable all reads and previews",
          isOn: Binding(
            get: { allOn },
            set: { setAll($0) })
        )
        .toggleStyle(.switch)
        .disabled(eligible.isEmpty)
        .accessibilityValue(
          "\(eligible.intersection(draft.enabled).count) of \(eligible.count) available")
        if !allOn && canDisable {
          Button("Disable all") { setAll(false) }
        }
      }
      if !libraries.isEmpty {
        Text(
          "Includes image previews from " + libraries.joined(separator: " and ")
            + ". Images can include location."
        )
        .font(.caption).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      }
      Text(
        "New sources start with Search only where available. Saved copies stay unchanged."
      )
      .font(.caption).foregroundStyle(.secondary)
      SourceBulkCheckView(mcpVM: mcpVM, sources: Set(MCPSource.allCases))
    }
  }

  private func setAll(_ enabled: Bool) {
    if target.grant == nil { draft.individualLocalAccess = true }
    draft.setAll(enabled, grant: target.grant, policy: original)
  }
}
