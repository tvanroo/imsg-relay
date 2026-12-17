import Foundation
import RelayReadModel

/// Compare only the effective permissions of this connection. Never inspect source content,
/// user activity, or the inbox to detect changes. A hint does not replace per-request checks.
actor MCPAccessMonitor {
  private struct Stamp: Equatable {
    let modified: Date?
    let inode: UInt64?
    let routes: UInt64?
    let pairing: Bool
  }

  private struct Rights: Equatable {
    var reads = Set<MCPSource>()
    var previews = Set<MCPSource>()
    var selections: [MCPSource: MCPResourceSelection] = [:]
    var routes = Set<UUID>()
    var pairing = false
  }

  private let policy: MCPPolicyStore
  private let caller: MCPCallerKind
  private let mail: MCPMailAccess?
  private let pairing: MCPLocalPairing?
  private var previous: Stamp?
  private var rights: Rights?

  init(
    policy: MCPPolicyStore, caller: MCPCallerKind, mail: MCPMailAccess?,
    pairing: MCPLocalPairing?
  ) {
    self.policy = policy
    self.caller = caller
    self.mail = mail
    self.pairing = pairing
  }

  func reset() async {
    previous = nil
    rights = nil
    _ = await changed()
  }

  func changed() async -> Bool {
    // Policy writes atomically replace the file. An unchanged poll touches only metadata
    // and in-memory flags. No file handles, timers, or observers survive the session.
    let info = try? FileManager.default.attributesOfItem(atPath: policy.fileURL.path)
    let current = Stamp(
      modified: info?[.modificationDate] as? Date,
      inode: (info?[.systemFileNumber] as? NSNumber)?.uint64Value,
      routes: await mail?.routeGeneration, pairing: await pairing?.available(for: caller) == true)
    guard current != previous else { return false }
    let policySnapshot = policy.freshSnapshot()
    var next = Rights()
    for source in caller.catalogRevision.sources
    where policySnapshot.isAllowed(source: source, for: caller) {
      next.reads.insert(source)
      if policySnapshot.isPhotoPreviewAllowed(for: caller, source: source) {
        next.previews.insert(source)
      }
      next.selections[source] = policySnapshot.effectiveSelection(for: caller, source: source)
    }
    next.routes = await mail?.visibleRoutes(for: caller) ?? []
    next.pairing = current.pairing
    let changed = rights != nil && next != rights
    previous = current
    rights = next
    return changed
  }
}

extension MCPServer {
  func startLocalNotifications() -> Bool {
    notificationSession = accessMonitor != nil
    return notificationSession
  }

  func stopLocalNotifications() { notificationSession = false }

  func localAccessChanged() async -> Bool {
    guard notificationSession, hasInitializedNotification, initializedVersion == .v20251125,
      let accessMonitor
    else { return false }
    let changed = await accessMonitor.changed()
    return changed && notificationSession && hasInitializedNotification
      && initializedVersion == .v20251125
  }

  static let accessInstructions =
    "At each task start, after permission changes or denials, refresh tools/list and call sources_list. "
    + "Check assistant_routes before sending notes. Use only current permissions. Never retry a write automatically."
}
