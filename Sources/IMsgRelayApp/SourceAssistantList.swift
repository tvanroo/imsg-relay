import Foundation
import RelayMCP
import RelayReadModel

/// Only describes the selected source. A request for Mail must not change the
/// status of a Messages connection that already has read access.
struct SourceAssistantRow: Identifiable {
  enum Connection {
    case local(HarnessID)
    case cloud(CloudAuthorizedGrant)
  }

  enum Status: String, CaseIterable {
    case allowed = "Allowed"
    case review = "Check setup"
    case off = "Off"
  }

  let connection: Connection
  let status: Status
  let detail: String
  var cloudLabel: String? = nil

  var id: String {
    switch connection {
    case .local(let harness): "local/" + harness.rawValue
    case .cloud(let grant): "cloud/" + grant.grantId
    }
  }

  var name: String {
    switch connection {
    case .local(let harness): harness.displayName
    case .cloud(let grant): cloudLabel ?? grant.connectionLabel
    }
  }

  static func rows(
    for source: MCPSource, policy: MCPPolicySnapshot, detections: [HarnessDetectionResult],
    grants: [CloudAuthorizedGrant], deviceID: String?, now: Date,
    nickname: (CloudAuthorizedGrant) -> String = { _ in "" }
  ) -> [Self] {
    guard LiveScopedReaders.isSupportedInBuild(source) else { return [] }
    func previewDetail(_ allowed: Bool, previews: @autoclosure () -> Bool) -> String {
      guard allowed, source == .photos || source == .immich else { return "" }
      return previews() ? " · Includes previews" : " · Metadata only"
    }
    var rows = detections.compactMap { item -> Self? in
      guard item.status == .configured else { return nil }
      let expected = policy.localAssistants[item.harness.rawValue]
      let identity = item.assistantIdentity == expected ? expected : nil
      let connection = Connection.local(item.harness)
      if !source.isExpanded {
        let allowed = policy.localReadSources(for: identity).contains(source)
        let previews = previewDetail(
          allowed, previews: policy.localPreviewSources(for: identity).contains(source))
        let shared = policy.usesIndividualLocalAccess ? "" : " · Shared"
        return Self(
          connection: connection, status: allowed ? .allowed : .off,
          detail: "Local · " + (allowed ? "Read only" : "Off") + shared + previews)
      }
      guard let identity, policy.local.contains(source),
        let selection = policy.selections(for: identity)[source]
      else { return Self(connection: connection, status: .off, detail: "Local · Off") }
      let full = selection.canReadContent && policy.localContentSources.contains(source)
      let level = full ? "Full content" : "Search only"
      return Self(
        connection: connection, status: .allowed,
        detail: "Local · \(level) · \(selection.resourceIDs.count) selected")
    }
    for grant in grants where grant.canReview(source, on: deviceID, at: now) {
      let access = CloudAssistantAccess(
        grant: grant, policy: policy, deviceID: deviceID, now: now, nickname: nickname(grant))
      guard access.canEdit else { continue }
      let missingSelection =
        source.isExpanded && grant.sources.contains(source)
        && policy.local.contains(source) && policy.remote.contains(source)
      let status: Status =
        access.allowed.contains(source) ? .allowed : missingSelection ? .review : .off
      let previews = previewDetail(
        status == .allowed,
        previews: policy.isPhotoPreviewAllowed(for: grant.caller, source: source))
      rows.append(
        Self(
          connection: .cloud(grant), status: status,
          detail: "Cloud · " + access.status(for: source) + previews,
          cloudLabel: access.displayLabel))
    }
    return rows
  }
}

struct SourceAssistantFilter {
  var query = ""
  var status: SourceAssistantRow.Status?

  var active: Bool { !query.isEmpty || status != nil }

  func matches(_ rows: [SourceAssistantRow]) -> [SourceAssistantRow] {
    let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
    return rows.filter { row in
      guard status == nil || row.status == status else { return false }
      return term.isEmpty
        || [row.name, row.detail, row.status.rawValue].contains {
          $0.localizedCaseInsensitiveContains(term)
        }
    }
  }
}
