import RelayReadModel
import SwiftUI

extension MCPPolicySnapshot {
  var supportedLocalSources: Set<MCPSource> {
    local.intersection(LiveScopedReaders.supportedSources)
  }

  var supportedRemoteSources: Set<MCPSource> {
    remote.intersection(supportedLocalSources)
  }
}

struct SourceBulkPolicy {
  let eligible: Set<MCPSource>
  let enabled: Set<MCPSource>
  var allEnabled: Bool { !eligible.isEmpty && eligible.isSubset(of: enabled) }

  init(_ snapshot: MCPPolicySnapshot, remote: Bool) {
    eligible = remote ? snapshot.supportedLocalSources : LiveScopedReaders.supportedSources
    enabled = remote ? snapshot.remote.intersection(snapshot.local) : snapshot.local
  }

  /// Apply once inside policyStore.update. The store narrows saved selections in the same write.
  /// Enabling a source does not restore any removed grants or change the preview preference.
  static func setAll(_ enabled: Bool, remote: Bool, in snapshot: inout MCPPolicySnapshot) {
    // Preserve older saved limits on enable. Only an explicit disable removes those limits.
    let eligible = Self(snapshot, remote: remote).eligible
    if remote {
      snapshot.remoteContentSources.formIntersection(snapshot.remote)
      snapshot.remote = enabled ? snapshot.remote.union(eligible).intersection(snapshot.local) : []
    } else {
      snapshot.localContentSources.formIntersection(snapshot.local)
      snapshot.local = enabled ? snapshot.local.union(eligible) : []
      snapshot.remote.formIntersection(snapshot.local)
      // Cloud policy rejects previews when neither image source is locally permitted.
      if !enabled { snapshot.photoPreviewAllowed = false }
    }
    snapshot.localContentSources.formIntersection(snapshot.local)
    snapshot.remoteContentSources.formIntersection(snapshot.remote)
    snapshot.remoteContentSources.formIntersection(snapshot.localContentSources)
  }
}

struct SourceBulkAccessControl: View {
  @ObservedObject var mcpVM: RelayMCPViewModel
  let remote: Bool

  var body: some View {
    let state = SourceBulkPolicy(mcpVM.policy, remote: remote)
    VStack(alignment: .leading, spacing: 5) {
      HStack {
        Toggle(
          "Enable all sources",
          isOn: Binding(
            get: { state.allEnabled },
            set: { mcpVM.setAllSources($0, remote: remote) })
        )
        .toggleStyle(.switch)
        .disabled(state.eligible.isEmpty)
        .accessibilityLabel(
          remote ? "All eligible Cloud Bridge sources" : "All sources on this Mac"
        )
        .accessibilityIdentifier(remote ? "source.all.cloud" : "source.all.local")
        .accessibilityValue(
          "\(state.enabled.intersection(state.eligible).count) of \(state.eligible.count) available sources enabled"
        )
        Spacer()
        if !state.allEnabled && !state.enabled.isEmpty {
          Button("Disable all") { mcpVM.setAllSources(false, remote: remote) }
            .controlSize(.small)
            .accessibilityLabel(
              remote ? "Disable all Cloud Bridge sources" : "Disable all sources on this Mac")
        }
      }
      .disabled(mcpVM.isCloudBusy)
      if state.eligible.isEmpty {
        Text("Enable an available source on this Mac first.")
      } else {
        Text(
          remote
            ? "Only sources enabled on this Mac are eligible. Disabling them removes affected remote approvals."
            : "Disabling all removes assistant selections and turns off cloud access and photo previews."
        )
        Text(
          "New sources start with Search only where available. Existing Full content choices stay on."
        )
      }
    }
    .font(.callout)
    .fixedSize(horizontal: false, vertical: true)
  }
}
