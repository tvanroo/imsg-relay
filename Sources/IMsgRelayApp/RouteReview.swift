import RelayCore
import SwiftUI

/// Compare by connection identity, including consequences outside the sheet's current endpoint.
struct RouteReview {
  struct Permission: Identifiable {
    struct ID: Hashable {
      let endpoint: CopyEndpoint
      let reading: Bool
    }
    let endpoint: CopyEndpoint
    let reading: Bool
    let enabled: Bool
    var id: ID { ID(endpoint: endpoint, reading: reading) }
  }

  struct Change: Identifiable {
    let row: RouteChoice
    let title: String
    let detail: String
    let willCatchUp: Bool
    var id: CopyRoute { row.id }

    var heading: String {
      guard row.configured else { return title }
      if row.summary == "Manual" && row.scope.hasPrefix("Manual") { return title }
      return title + " · " + row.summary
    }
  }

  var hasChanges: Bool { !permissions.isEmpty || !changes.isEmpty }

  var heading: String {
    switch changes.count {
    case 0: permissions.isEmpty ? "Review changes" : "Review permissions"
    case 1: "Review changes · 1 route affected"
    default: "Review changes · \(changes.count) routes affected"
    }
  }

  let permissions: [Permission]
  private(set) var changes: [Change] = []
  private(set) var unchanged: [RouteChoice] = []

  init(
    before: [RouteChoice], after: [RouteChoice], original: MultiRelayConfig,
    draft: MultiRelayConfig, endpoint: CopyEndpoint, backupPaused: Bool = false,
    name: (CopyEndpoint) -> String = { _ in "Immich" }
  ) {
    let old = original.routePolicy
    let new = draft.routePolicy
    let reads = old.readDisabled.symmetricDifference(new.readDisabled)
    let writes = old.writeDisabled.symmetricDifference(new.writeDisabled)
    permissions =
      (reads.map {
        Permission(endpoint: $0, reading: true, enabled: !new.readDisabled.contains($0))
      }
      + writes.map {
        Permission(endpoint: $0, reading: false, enabled: !new.writeDisabled.contains($0))
      }).sorted { lhs, rhs in
        if lhs.reading != rhs.reading { return lhs.reading }
        return name(lhs.endpoint).localizedStandardCompare(name(rhs.endpoint)) == .orderedAscending
      }
    let previous = Dictionary(before.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    let catchUp = draft.photoCatchUpIDs(after: original, manuallyPaused: backupPaused)
    for row in after {
      let route = row.id
      let was = previous[route]
      let configured = was?.configured == true
      let local = route.from == endpoint || route.to == endpoint
      var notes: [String] = []
      if old.sourceRefusals.contains(route) != new.sourceRefusals.contains(route) {
        notes.append(
          new.sourceRefusals.contains(route)
            ? "Source blocks this destination" : "Source allows this destination")
      }
      if old.destinationRefusals.contains(route) != new.destinationRefusals.contains(route) {
        notes.append(
          new.destinationRefusals.contains(route)
            ? "Destination refuses this source" : "Destination accepts this source")
      }
      if old.paused.contains(route) != new.paused.contains(route) {
        notes.append(new.paused.contains(route) ? "Manual pause added" : "Manual pause removed")
      }
      let specific = !notes.isEmpty
      var preferenceChanged = false
      if case .storage(let id) = route.from {
        preferenceChanged = old.preferredLibrary(for: id) != new.preferredLibrary(for: id)
        if preferenceChanged || (row.configured && draft.routes(.photos, to: id)) {
          let preferred =
            new.preferredLibrary(for: id) == .applePhotos ? "Apple Photos" : name(route.from)
          notes.append("Preferred library for conflicts · " + preferred)
        }
      }
      let explicit = specific || reads.contains(route.from) || writes.contains(route.to)
      guard configured || row.configured || specific || preferenceChanged else { continue }
      var becamePrimary = false
      var becameSecondary = false
      var willCatchUp = false
      if let source = route.from.archiveSource, case .storage(let id) = route.to, row.configured {
        let primary = draft.primaryID(for: source) == id
        let wasPrimary = original.primaryID(for: source) == id
        becamePrimary = primary && !wasPrimary
        becameSecondary = !primary && wasPrimary
        willCatchUp = source == .photos && catchUp.contains(id) && row.blockers.isEmpty
        if !configured { notes.append(primary ? "Primary archive" : "Additional copy") }
      }
      let title: String
      if configured != row.configured {
        title = row.configured ? "Add route" : "Remove route"
      } else if preferenceChanged {
        title = "Change preferred library"
      } else if becamePrimary {
        title = "Make primary archive"
      } else if becameSecondary {
        title = "Keep as additional copy"
      } else if explicit || was?.blockers != row.blockers || was?.scope != row.scope || willCatchUp
      {
        title = row.configured ? "Update route" : "Update permissions"
      } else {
        if local && row.configured { unchanged.append(row) }
        continue
      }
      if row.configured {
        notes.insert(row.scope, at: 0)
      } else {
        notes.append(configured ? "Existing copies stay in place." : "No copy is set up.")
      }
      changes.append(
        Change(
          row: row, title: title, detail: notes.joined(separator: "\n"), willCatchUp: willCatchUp))
    }
  }
}

struct RouteReviewView: View {
  let review: RouteReview
  let name: (CopyEndpoint) -> String

  var body: some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 12) {
        if !review.hasChanges {
          Text("No route changes to save. Go back to edit or cancel to close.")
        }
        ForEach(review.permissions) { permission in
          let action = permission.reading ? "Read from " : "Write to "
          Text(action + name(permission.endpoint) + (permission.enabled ? " · On" : " · Off"))
            .font(.headline)
        }
        if !review.permissions.isEmpty {
          Text("These permissions apply to all saved copies for the connection.")
            .foregroundStyle(.secondary)
        }
        ForEach(review.changes) { change in
          RouteReviewRow(change: change)
        }
        if !review.unchanged.isEmpty {
          DisclosureGroup("Unchanged routes for this connection (\(review.unchanged.count))") {
            ForEach(review.unchanged) { row in
              Text(row.title + " · " + row.summary)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
          }
        }
        if review.hasChanges {
          Text(
            """
            Automatic routes catch up under your current filters after the last block clears. \
            Manual imports wait for you. Removing a route keeps its restrictions.
            """
          )
          .foregroundStyle(.secondary)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }
}

private struct RouteReviewRow: View {
  let change: RouteReview.Change

  var body: some View {
    VStack(alignment: .leading, spacing: 5) {
      Text(change.row.title).font(.headline)
      Text(change.heading)
        .fontWeight(.medium)
      Text(change.detail).foregroundStyle(.secondary)
      if change.willCatchUp {
        Text("This copy will catch up on missed photos.")
      }
      ForEach(change.row.blockers, id: \.self) { issue in
        Label(issue, systemImage: "exclamationmark.circle")
      }
    }
    .fixedSize(horizontal: false, vertical: true)
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .combine)
    .padding(12)
    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
  }
}
