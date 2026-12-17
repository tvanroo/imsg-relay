import RelayReadModel
import SwiftUI

/// One explicit change to this source's read ceiling. The policy store narrows
/// existing grants on reduction. Raising the ceiling never creates a selection.
extension MCPPolicySnapshot {
  mutating func setSourceDefault(_ level: SourceAccess, for source: MCPSource) {
    guard level == .off || LiveScopedReaders.isSupportedInBuild(source),
      source.isExpanded || level != .search
    else { return }
    if level == .off {
      local.remove(source)
      remote.remove(source)
      if local.isDisjoint(with: [.photos, .immich]) { photoPreviewAllowed = false }
    } else {
      local.insert(source)
      remote.insert(source)
    }
    if source.isExpanded && level == .full {
      localContentSources.insert(source)
      remoteContentSources.insert(source)
    } else {
      localContentSources.remove(source)
      remoteContentSources.remove(source)
    }
  }
}

extension RelayMCPViewModel {
  func setSourceDefault(_ level: SourceAccess, for source: MCPSource, expected: MCPPolicySnapshot) {
    guard !isCloudBusy, !trialShutdownRequired || level == .off else { return }
    do {
      policy = try policyStore.update { snapshot in
        guard snapshot == expected else { throw CocoaError(.fileWriteFileExists) }
        snapshot.setSourceDefault(level, for: source)
      }
      mcpErrorMessage = nil
      refreshKeepAwakeConditions()
      Task {
        await pushPolicyVersionToTunnel(policy.policyVersion)
        await syncRemotePolicyIfBound()
      }
    } catch {
      mcpErrorMessage = "Couldn’t save the default. Reopen this source and check its permissions."
    }
  }
}

struct SourceDefaultAccess: View {
  @ObservedObject var model: RelayMCPViewModel
  let source: MCPSource

  private struct Change: Identifiable {
    let id = UUID()
    let source: MCPSource
    let level: SourceAccess
    let original: MCPPolicySnapshot
  }

  static func impact(for source: MCPSource, level: SourceAccess, individual: Bool) -> String {
    if level == .off { return "Assistants will lose access to this source." }
    if source.isExpanded { return "Each assistant still needs a selection of items." }
    var text = "Previously approved assistants may regain access immediately."
    if !individual { text += " This includes all shared local assistants." }
    if source == .photos || source == .immich {
      text += " Previously approved image previews may include location."
    }
    return text
  }

  @State private var change: Change?
  private func label(_ level: SourceAccess) -> String {
    source.isExpanded || level == .off ? level.title : "Read"
  }

  var body: some View {
    let local = model.accessLimit(source, remote: false)
    let cloud = model.accessLimit(source, remote: true)
    let shared = !source.isExpanded && !model.policy.usesIndividualLocalAccess
    let mixed = local != cloud
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Text("Default for assistant reads").font(.headline)
        Menu {
          ForEach(SourceAccess.allCases.filter { source.isExpanded || $0 != .search }, id: \.self) {
            level in
            Button(label(level)) {
              change = Change(source: source, level: level, original: model.policy)
            }
            .disabled((!mixed && level == local) || (model.trialShutdownRequired && level != .off))
          }
        } label: {
          Text(mixed ? "Custom" : label(local))
        }
        .fixedSize()
        .disabled(model.isCloudBusy)
        .accessibilityLabel("Default read access for " + source.displayName)
      }
      if mixed {
        Text("On this Mac · \(label(local))    Cloud Bridge · \(label(cloud))")
          .font(.callout).foregroundStyle(.secondary)
      }
      Text(
        shared
          ? "Older local assistants share the Mac setting. Review each other connection below."
          : "This sets the most an assistant can read. Choose individual access below."
      ).font(.callout).foregroundStyle(.secondary)
      DisclosureGroup("Advanced limits") {
        LabeledContent("On this Mac") {
          SourceAccessControl(mcpVM: model, source: source, remote: false)
        }
        LabeledContent("Cloud Bridge") {
          SourceAccessControl(mcpVM: model, source: source, remote: true)
        }
        Text("Cloud access can be more restrictive. Lowering either limit can remove access.")
          .font(.callout).foregroundStyle(.secondary)
      }
    }
    .alert(item: $change) { item in
      let detail = Self.impact(
        for: item.source, level: item.level, individual: item.original.usesIndividualLocalAccess)
      return Alert(
        title: Text("Set \(item.source.displayName) to \(label(item.level))?"),
        message: Text(
          "This replaces both Mac and Cloud limits for this source. Lower limits can remove access. "
            + detail + " Saved copies are unchanged."),
        primaryButton: .default(Text("Apply default")) {
          guard item.source == source else { return }
          model.setSourceDefault(item.level, for: item.source, expected: item.original)
        }, secondaryButton: .cancel())
    }
  }
}
