import RelayMCP
import RelayReadModel
import SwiftUI

enum AssistantPermissionPreset: String, CaseIterable, Identifiable {
  case readOnly
  case noSending
  case fullAccess

  var id: Self { self }

  var title: String {
    switch self {
    case .readOnly: "Read only"
    case .noSending: "Read & receive notes"
    case .fullAccess: "Full access · You press Send"
    }
  }

  var description: String {
    switch self {
    case .readOnly:
      "Read available sources. Image previews, assistant notes and drafts are off."
    case .noSending:
      "Read available sources and mark incoming assistant notes as read. No outgoing notes or drafts."
    case .fullAccess:
      "Read available sources and permitted previews. Exchange notes with approved assistants and prepare drafts on this Mac."
    }
  }

  var allowsSending: Bool { self == .fullAccess }
  var allowsReceiving: Bool { self != .readOnly }
  var allowsPreviews: Bool { self == .fullAccess }

  /// Start with permitted reads. A preset never fills missing categories, adds locations,
  /// raises Mac or cloud limits, or extends an assistant's existing OAuth scope.
  func sources(
    saved: AssistantDraft, policy: MCPPolicySnapshot, grant: CloudAuthorizedGrant?
  ) -> AssistantDraft {
    var result = AssistantDraft()
    result.catalog = saved.catalog
    result.individualLocalAccess = grant == nil
    let libraries: Set<MCPSource> = [.photos, .immich]
    let eligible = result.bulkSources(grant: grant, policy: policy)
    for source in eligible {
      if !source.isExpanded {
        if libraries.contains(source), !allowsPreviews, grant?.allowsPhotoPreview == true {
          continue
        }
        result.legacy.insert(source)
        continue
      }
      guard let selection = saved.selections[source], saved.isComplete(source) else { continue }
      if let grant, !grant.requestedSources.contains(source) && !grant.sources.contains(source) {
        continue
      }
      if source == .folders && !selection.resourceIDs.isSubset(of: policy.folderBookmarks.keys) {
        continue
      }
      let full =
        selection.canReadContent && policy.localContentSources.contains(source)
        && (grant == nil
          || (policy.remoteContentSources.contains(source)
            && grant?.requestedContentSources.contains(source) == true))
      result.selections[source] = selection
      result.set(full ? .full : .search, for: source)
      if !result.isComplete(source) { result.set(.off, for: source) }
    }
    if grant == nil && allowsPreviews {
      result.localPreviews = result.legacy.intersection(libraries)
    }
    return result
  }
}

struct AssistantPermissionPresetPicker: View {
  @Binding var selection: AssistantPermissionPreset?
  var emptyTitle = "Customize"

  var body: some View {
    VStack(alignment: .leading, spacing: 5) {
      Picker("Access", selection: $selection) {
        ForEach(AssistantPermissionPreset.allCases) { item in
          Text(item.title).tag(Optional(item))
        }
        Divider()
        Text(emptyTitle).tag(AssistantPermissionPreset?.none)
      }
      if let selection {
        Text(selection.description)
          .foregroundStyle(.secondary)
          .font(.callout)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }
}

extension AssistantTarget {
  var permissionIdentity: MCPAssistantIdentity {
    switch self {
    case .local(_, let id): id
    case .remote(let grant): grant.identity
    }
  }
}

struct AssistantPermissionPlan {
  let identity: MCPAssistantIdentity
  var original: AssistantMailSettings
  var loadingLocations = false
  var preset: AssistantPermissionPreset?
  var send: Bool
  var receive: Bool

  init(target: AssistantTarget, settings: AssistantMailSettings) {
    identity = target.permissionIdentity
    original = settings
    send = settings.send.contains(identity)
    receive = settings.receive.contains(identity)
  }

  mutating func choose(_ choice: AssistantPermissionPreset?, grant: CloudAuthorizedGrant?) {
    preset = choice
    guard let choice else { return }
    send = choice.allowsSending && (grant?.allowsAssistantSend ?? true)
    receive = choice.allowsReceiving && (grant?.allowsAssistantReceive ?? true)
  }

  /// Remove rights before a source save. Added rights wait for a successful source save.
  var narrowed: AssistantMailSettings {
    var safe = original
    safe.setLimits(
      identity, sends: send && original.send.contains(identity),
      receives: receive && original.receive.contains(identity))
    return safe
  }

  var requested: AssistantMailSettings {
    var result = narrowed
    result.setLimits(identity, sends: send, receives: receive)
    return result
  }

  var stopsFlows: Bool { narrowed.flows != original.flows }

  func valid(for draft: AssistantDraft, grant: CloudAuthorizedGrant?) -> Bool {
    guard !loadingLocations else { return false }
    guard send || receive else { return true }
    guard let grant else { return draft.individualLocalAccess }
    return (!send || grant.allowsAssistantSend) && (!receive || grant.allowsAssistantReceive)
  }
}

extension AssistantDraft {
  func newReadNotice(comparedTo saved: AssistantDraft) -> String? {
    let added = enabled.subtracting(saved.enabled)
    guard !added.isEmpty else { return nil }
    let names = MCPSource.allCases.filter(added.contains).map(\.displayName).joined(separator: ", ")
    return "Saving adds read access to \(names). Choose Customize to turn these sources off."
  }
}

struct AssistantPermissionControls: View {
  @ObservedObject var mcpVM: RelayMCPViewModel
  let target: AssistantTarget
  let original: MCPPolicySnapshot
  let saved: AssistantDraft
  let firstSource: MCPSource?
  let stillApproved: Bool
  @Binding var draft: AssistantDraft
  @Binding var plan: AssistantPermissionPlan

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      AssistantPermissionPresetPicker(
        selection: Binding(
          get: { plan.preset },
          set: { choice in
            plan.choose(choice, grant: target.grant)
            plan.loadingLocations = choice == .fullAccess && target.grant != nil
            if let choice {
              draft = choice.sources(saved: saved, policy: original, grant: target.grant)
            }
          }))
      Text(
        "Mac data stays read-only. For texts and emails, you choose the recipient and press Send in Messages or Mail. "
          + "Your assistant can still reply in chat."
      )
      .font(.callout).foregroundStyle(.secondary)
      if plan.loadingLocations {
        ProgressView("Checking available locations…")
      } else if let preset = plan.preset {
        review(preset)
      } else {
        if target.grant == nil && !saved.individualLocalAccess {
          LocalAccessChoice(draft: $draft, saved: saved)
            .onChange(of: draft.individualLocalAccess) { _, individual in
              if !individual {
                plan.send = false
                plan.receive = false
              }
            }
        }
        messaging
        Divider()
        if let firstSource {
          sourceRow(firstSource)
          Divider()
        }
        AssistantBulkAccess(target: target, original: original, mcpVM: mcpVM, draft: $draft)
        Text("New items in selected locations are included. New locations start off.")
          .font(.callout).foregroundStyle(.secondary)
        ForEach(SourceGroup.allCases, id: \.self) { group in
          Text(group.rawValue).font(.headline).accessibilityAddTraits(.isHeader)
          ForEach(group.sources.filter { $0 != firstSource }, id: \.self) { source in
            sourceRow(source)
          }
          Divider()
        }
      }
    }
  }

  private func names(_ sources: Set<MCPSource>) -> String {
    MCPSource.allCases.filter(sources.contains).map(\.displayName).joined(separator: ", ")
  }

  private func review(_ preset: AssistantPermissionPreset) -> some View {
    let skipped = LiveScopedReaders.supportedSources.subtracting(draft.enabled)
    let previews =
      target.grant.map {
        CloudPreviewStatus(
          approved: $0.allowsPhotoPreview, allowedOnMac: original.photoPreviewAllowed
        )
        .libraries(in: draft.legacy)
      } ?? Array(draft.localPreviews)
    return VStack(alignment: .leading, spacing: 8) {
      if let notice = draft.newReadNotice(comparedTo: saved) {
        Label(notice, systemImage: "exclamationmark.triangle")
          .foregroundStyle(.orange)
      }
      Text(draft.enabled.isEmpty ? "No source reads" : "Read · " + names(draft.enabled))
      if !skipped.isEmpty {
        Text("Off · " + names(skipped))
          .foregroundStyle(.secondary)
      }
      if preset == .fullAccess && target.grant != nil {
        Text("New sources include all eligible locations. Choose Customize to narrow access.")
      } else {
        Text("Only saved locations and categories within current permissions are included.")
      }
      if !previews.isEmpty {
        Text("Previews · " + names(Set(previews)) + ". Images can include location.")
      } else if !preset.allowsPreviews && target.grant?.allowsPhotoPreview == true {
        Text(
          "Photo libraries stay off because this connection includes previews with library access.")
      }
      Text("Assistant notes · " + plan.requested.summary(plan.identity))
      if preset.allowsSending != plan.send || preset.allowsReceiving != plan.receive {
        Text("Some messaging permissions are unavailable. Pair again to request them.")
      }
      Text(
        "Existing flows follow these permissions. New directions stay off until enabled in Flows.")
      Button("Customize…") { plan.preset = nil }
    }
    .font(.callout)
    .fixedSize(horizontal: false, vertical: true)
  }

  private var messaging: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text("Assistant notes").font(.headline)
      Toggle("Share notes with assistants or prepare drafts", isOn: $plan.send)
        .disabled(target.grant?.allowsAssistantSend == false && !plan.send)
      Toggle("Allow receiving and marking notes read", isOn: $plan.receive)
        .disabled(target.grant?.allowsAssistantReceive == false && !plan.receive)
      if target.grant == nil && !draft.individualLocalAccess {
        Text("Choose separate access to use assistant notes.")
      } else if let grant = target.grant,
        !grant.allowsAssistantSend || !grant.allowsAssistantReceive
      {
        Text("Pair again to request messaging permissions this connection doesn’t have.")
      }
      Text("Use Flows to choose assistants or Drafts on this Mac.")
    }
    .toggleStyle(.checkbox)
    .font(.callout)
    .disabled(target.grant == nil && !draft.individualLocalAccess)
  }

  @ViewBuilder private func sourceRow(_ source: MCPSource) -> some View {
    let remote = target.grant != nil
    let ceiling = mcpVM.accessLimit(source, remote: remote)
    if let problem = SourceReadiness.unsupportedInBuild(source) {
      HStack {
        Label(source.displayName, systemImage: source.systemImage)
        Spacer()
        if draft.level(source) != .off {
          Button("Turn off") { draft.set(.off, for: source) }
            .accessibilityLabel("Turn off saved access to \(source.displayName)")
        }
      }
      Text(problem.detail).font(.caption).foregroundStyle(.secondary)
    } else if source.isExpanded {
      let maximum = draft.maximum(source, grant: target.grant)
      AssistantSourcePicker(
        source: source, maximum: maximum,
        draft: $draft, bookmarks: original.folderBookmarks,
        saved: stillApproved ? saved.selections[source] : nil,
        contactsAllowed: saved.legacy.contains(.contacts)
          && mcpVM.accessLimit(.contacts, remote: remote) != .off)
      if maximum == .off {
        Text("Off until this assistant’s current request is reviewed.")
          .font(.caption).foregroundStyle(.secondary)
      } else if draft.level(source) > ceiling {
        Text(
          remote
            ? "Saving also enables this level on this Mac and in Cloud Bridge. Other assistants need separate approval."
            : "Saving also enables this level on this Mac. Other assistants need separate approval."
        )
        .font(.caption).foregroundStyle(.secondary)
      }
    } else {
      AssistantReadRow(
        source: source, local: !remote,
        requested: target.grant?.requestedSources.contains(source) ?? true,
        available: ceiling != .off, draft: $draft,
        cloudPreviews: target.grant.map {
          CloudPreviewStatus(
            approved: $0.allowsPhotoPreview, allowedOnMac: original.photoPreviewAllowed)
        })
    }
  }
}

enum AssistantPermissionSave {
  case saved
  case retry(MCPPolicySnapshot, AssistantMailSettings, String)
  case changed(String)
}

extension RelayMCPViewModel {
  /// Each persistence layer can fail independently. Restrict first, then save sources,
  /// and only add messaging rights for the exact connection that was just saved.
  func savePermissions(
    _ draft: AssistantDraft, target: AssistantTarget, original: MCPPolicySnapshot,
    plan: AssistantPermissionPlan
  ) async -> AssistantPermissionSave {
    let changed = AssistantPermissionSave.changed(
      "This connection changed. Reopen it to review the latest access.")
    guard !isTornDown, !mailBusy, !isCloudBusy, policy == original,
      policyStore.reload() == original, mailSettings == plan.original,
      target.permissionIdentity == plan.identity, draft.isValid,
      plan.valid(for: draft, grant: target.grant)
    else { return changed }
    switch target {
    case .local(let harness, let identity):
      guard canEditLocalAccess(harness: harness, identity: identity) else { return changed }
    case .remote(let grant):
      guard let deviceID = cloudState.deviceId, grants.contains(grant),
        grant.isActive(on: deviceID, at: Date()), draft.permitted(for: grant, policy: original)
      else { return changed }
    }
    let narrowed = plan.narrowed
    let requested = plan.requested
    if requested != plan.original || narrowed != plan.original {
      guard assistantMail != nil, mailReady else {
        return .changed("Messaging is unavailable. Reopen this connection before changing access.")
      }
    }
    if narrowed != plan.original {
      guard await saveMail(narrowed, original: plan.original) else {
        return .changed(
          "Couldn’t confirm the messaging change. Source access was left alone. Reopen to review.")
      }
    }
    let restriction = narrowed == plan.original ? "" : " Messaging restrictions were saved."
    guard !isTornDown, mailSettings == narrowed, policy == original, !mailBusy,
      mailIssue == nil || (plan.original == requested && plan.preset == nil)
    else { return .changed("Reopen this connection to review permissions." + restriction) }
    let partial = AssistantPermissionSave.changed(
      "Source access was saved. Reopen this connection to check messaging permissions.")
    switch target {
    case .local(let harness, let identity):
      guard await saveLocalAccess(draft, harness: harness, identity: identity, original: original)
      else {
        let message = mcpErrorMessage ?? "Couldn’t save source access."
        return .retry(original, narrowed, message + restriction)
      }
    case .remote(let grant):
      switch await saveRemote(draft, grant: grant, original: original) {
      case .changed:
        return .changed("Cloud access changed. Reload choices to review." + restriction)
      case .retry(let current, let message):
        return .retry(current, narrowed, message + restriction)
      case .saved: break
      }
    }
    await mailUpdate?.value
    guard !isTornDown, mailSettings == narrowed, !mailBusy, policyStore.reload() == policy
    else { return partial }
    if requested != narrowed {
      guard let endpoint = messageConnections.first(where: { $0.id == plan.identity }),
        !plan.send || endpoint.supportsSend, !plan.receive || endpoint.supportsReceive
      else { return partial }
      if let grant = target.grant {
        guard
          grants.contains(where: {
            $0.identity == grant.identity && $0.clientId == grant.clientId
              && $0.grantRevision == grant.grantRevision + 1
              && $0.isActive(on: grant.deviceId, at: Date())
          })
        else { return partial }
      }
      guard await saveMail(requested, original: narrowed) else { return partial }
    }
    guard mailSettings == requested,
      mailIssue == nil || (plan.original == requested && plan.preset == nil)
    else { return partial }
    return .saved
  }
}
