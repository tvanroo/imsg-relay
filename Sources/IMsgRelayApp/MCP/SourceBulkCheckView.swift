import RelayReadModel
import SwiftUI

struct SourceBulkCheckView: View {
  @ObservedObject var mcpVM: RelayMCPViewModel
  let sources: Set<MCPSource>
  var relayVM: RelayViewModel?
  @StateObject private var checks = SourceBulkChecks()
  @State private var expanded = false
  @State private var includeImmich = false

  var body: some View {
    let local = SourceBulkChecks.localSources(sources)
    let current = checks.currentResults(
      readiness: mcpVM.sourceReadiness, statuses: mcpVM.tccStatuses)
    VStack(alignment: .leading, spacing: 6) {
      if !sources.isEmpty {
        HStack {
          if let active = checks.active {
            ProgressView(
              "Checking \(active.displayName) · \(checks.results.count) of \(checks.queue.count)",
              value: Double(checks.results.count), total: Double(checks.queue.count))
            Button("Cancel") { checks.cancel() }
              .accessibilityLabel("Cancel setup checks")
          } else {
            Button(
              local.isEmpty ? "Check Immich server" : "Check all setup", systemImage: "checklist"
            ) {
              expanded = false
              checks.start(sources, includeImmich: includeImmich || local.isEmpty)
            }
            .accessibilityIdentifier("source.check.all")
            .accessibilityHint("Checks \(local.count) local sources without changing access")
          }
        }
        Text(
          "Checks setup on this Mac without changing permissions or sending results to assistants."
        )
        .font(.caption).foregroundStyle(.secondary)
      }
      if !local.isEmpty && sources.contains(.immich) {
        Toggle("Include a check of my Immich server", isOn: $includeImmich)
          .disabled(checks.active != nil)
      }
      if !checks.queue.isEmpty && (checks.cancelled || checks.id == nil || !checks.results.isEmpty)
      {
        DisclosureGroup(isExpanded: $expanded) {
          VStack(alignment: .leading, spacing: 7) {
            ForEach(checks.queue, id: \.self) { source in
              if let result = current[source] {
                VStack(alignment: .leading, spacing: 2) {
                  Text(source.displayName).fontWeight(.medium)
                  SourceReadinessResult(title: source.displayName, result: result)
                }
              } else if checks.results[source] != nil {
                Text("\(source.displayName) · Check again")
              } else if checks.cancelled {
                Text("\(source.displayName) · Not checked")
              }
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.vertical, 6)
        } label: {
          Text(
            "\(checks.cancelled ? "Cancelled" : "Setup results") · \(current.count) of \(checks.queue.count) checked"
          )
        }
      }
    }
    .font(.callout)
    .fixedSize(horizontal: false, vertical: true)
    .task(id: checks.id) {
      guard let runID = checks.id else { return }
      let relay = relayVM ?? mcpVM.setupRelayVM
      await checks.run(runID) { source in
        SourceCheckContext(source, in: mcpVM)
      } read: { source in
        if relay == nil && (source == .messages || source == .photos) { return nil }
        let probe = SourceReadinessProbe(
          source: source, messagesPath: relay?.config.messagesDBPath,
          photosPath: relay?.multiConfig.photos.resolvedPhotosDatabasePath ?? "",
          bookmarks: source == .folders ? mcpVM.policy.folderBookmarks : [:],
          checker: mcpVM.tccChecker)
        return await SourceSetupObservation.read(probe)
      } publish: { source, observation in
        observation.publish(for: source, to: mcpVM, relayVM: relay)
      }
    }
    .onChange(of: sources) {
      checks.reset()
      includeImmich = false
    }
    .onDisappear { checks.cancel() }
  }
}
