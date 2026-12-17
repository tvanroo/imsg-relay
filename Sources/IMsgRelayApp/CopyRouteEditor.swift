import IMsgRelayCore
import RelayCore
import SwiftUI

extension CopyEndpoint {
  init?(source: String) {
    switch source {
    case "messages": self = .messages
    case "call_history": self = .voicemail
    case "photos": self = .photos
    case "notes": self = .notes
    case "voice_memos": self = .voiceMemos
    case "contacts": self = .contacts
    default: return nil
    }
  }
}

struct RouteChoice: Identifiable {
  let id: CopyRoute
  let title: String
  let scope: String
  let configured: Bool
  let blockers: [String]
  let target: EditorTarget
  let google: Bool
  let paused: Bool

  var summary: String {
    if !configured { return "No route" }
    if paused && blockers.count == 1 { return "Paused" }
    if !blockers.isEmpty { return "Blocked" }
    switch id.action {
    case .manualImport, .fileBackup: return "Manual"
    default: return "Enabled"
    }
  }
}

extension Array where Element == RouteChoice {
  // Route names can repeat. Preserve every other row and never use a label as an identifier.
  func prioritizing(_ route: CopyRoute?) -> Self {
    guard let route, let index = firstIndex(where: { $0.id == route }), index != startIndex else {
      return self
    }
    var result = self
    let selected = result.remove(at: index)
    result.insert(selected, at: startIndex)
    return result
  }
}

private enum RouteDirection: String, CaseIterable {
  case all = "All"
  case incoming = "Receives from"
  case outgoing = "Sends to"
}

struct CopyRouteEditor: View {
  @ObservedObject var vm: RelayViewModel
  @ObservedObject var voicemail: VoicemailGmailController = .shared
  let endpoint: CopyEndpoint
  let focusedRoute: CopyRoute?
  let focusedOnly: Bool
  let open: ((EditorTarget) -> Void)?
  @Environment(\.dismiss) private var dismiss
  @State private var draft: MultiRelayConfig
  @State private var query = ""
  @State private var openPermissions: Set<CopyRoute>
  @State private var blockedOnly = false
  @State private var direction: RouteDirection = .all
  @State private var reviewing = false
  @State private var failure: String?
  @State private var original: MultiRelayConfig

  init(
    vm: RelayViewModel, endpoint: CopyEndpoint, focusedRoute: CopyRoute? = nil,
    focusedOnly: Bool = false, open: ((EditorTarget) -> Void)?
  ) {
    if let focusedRoute,
      focusedOnly || vm.multiConfig.routePolicy.needsPermissionReview(focusedRoute)
    {
      _openPermissions = State(initialValue: [focusedRoute])
    } else {
      _openPermissions = State(initialValue: [])
    }
    self.focusedRoute = focusedRoute
    self.focusedOnly = focusedOnly
    self.vm = vm
    self.endpoint = endpoint
    self.open = open
    _original = State(initialValue: vm.multiConfig)
    _draft = State(initialValue: vm.multiConfig)
  }

  var body: some View {
    let choices = catalog.choices(in: draft, includeImpacted: reviewing).prioritizing(focusedRoute)
    let review = reviewing ? routeReview(choices) : nil
    let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
    let filtered = choices.filter { choice in
      if focusedOnly { return choice.id == focusedRoute }
      return choiceMatches(choice, search: search)
    }
    VStack(alignment: .leading, spacing: 12) {
      Text(name(endpoint)).font(.title2.bold()).lineLimit(2).help(name(endpoint))
      Text(review?.heading ?? (focusedOnly ? "Destination permissions" : "Configure routes"))
        .font(.headline)
      if let review {
        RouteReviewView(review: review, name: name)
      } else {
        Text(
          "Mac Relay can read from a source and write to a destination for saved copies. These switches never give assistants write access."
        )
        .foregroundStyle(.secondary)
        if !focusedOnly {
          HStack {
            if choices.contains(where: { $0.id.from == endpoint }) {
              permission("Allow reading", key: \.readDisabled, endpoint)
            }
            if choices.contains(where: { $0.id.to == endpoint }) {
              permission("Allow writing", key: \.writeDisabled, endpoint)
            }
            Spacer()
            let count = choices.filter(\.configured).count
            Text(count == 1 ? "1 route" : "\(count) routes").foregroundStyle(.secondary)
          }
          Divider()
          HStack {
            Picker("Direction", selection: $direction) {
              ForEach(RouteDirection.allCases, id: \.self) { Text($0.rawValue) }
            }.pickerStyle(.segmented).labelsHidden()
            Toggle("Blocked", isOn: $blockedOnly)
          }
          TextField("Find a source or destination", text: $query).textFieldStyle(.roundedBorder)
        }
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 10) {
            if filtered.isEmpty {
              if focusedOnly {
                Text("This destination is no longer available. Close this window to review access.")
              } else if choices.isEmpty {
                Text("Add compatible storage or a Google account to create a route.")
              } else {
                Text("No matching routes.")
                Button("Clear filters") {
                  query = ""
                  direction = .all
                  blockedOnly = false
                }
              }
            }
            ForEach(filtered) { choice in
              routeRow(choice)
            }
          }
        }
        Text(
          "Gmail can receive messages and voicemail. Use a library or storage for photos. File backups require storage other than Immich."
        )
        .font(.caption).foregroundStyle(.secondary)
      }
      if original != vm.multiConfig {
        Text("Settings changed. Reopen this sheet to review the new settings.").foregroundStyle(
          .orange)
      } else if vm.isRunningPhotosTask || vm.isRunningAdditionalSources {
        Text("Wait for the current transfer to finish before saving.").foregroundStyle(.secondary)
      } else if let failure {
        Text(failure).foregroundStyle(.red)
      }
      Divider()
      HStack {
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Spacer()
        if let review {
          Button("Back") { reviewing = false }
          Button("Save changes") {
            if vm.saveArchiveRoutes(draft) {
              dismiss()
            } else {
              failure = vm.lastError ?? "Check storage settings and try again."
            }
          }
          .keyboardShortcut(.defaultAction)
          .disabled(
            !review.hasChanges || vm.isRunningPhotosTask || vm.isRunningAdditionalSources
              || original != vm.multiConfig)
        } else {
          Button("Review changes") { reviewing = true }.keyboardShortcut(.defaultAction)
            .disabled(original == draft)
        }
      }
    }
    .padding(20)
    .frame(minWidth: 520, idealWidth: 640, minHeight: 400, idealHeight: 640)
    .interactiveDismissDisabled(draft != original)
  }

  private func choiceMatches(_ choice: RouteChoice, search: String) -> Bool {
    (direction == .all || (direction == .incoming ? choice.id.to : choice.id.from) == endpoint)
      && (!blockedOnly || !choice.blockers.isEmpty)
      && (search.isEmpty
        || (choice.title + " " + choice.scope).localizedCaseInsensitiveContains(search))
  }

  private func permission<T: Hashable>(
    _ label: String, key: WritableKeyPath<CopyRoutePolicy, Set<T>>, _ item: T
  ) -> some View {
    Toggle(
      label,
      isOn: Binding(
        get: { !draft.routePolicy[keyPath: key].contains(item) },
        set: { enabled in
          if enabled {
            draft.routePolicy[keyPath: key].remove(item)
          } else {
            draft.routePolicy[keyPath: key].insert(item)
          }
        }))
  }
}

extension CopyRouteEditor {
  private var catalog: CopyRouteCatalog {
    CopyRouteCatalog(vm: vm, voicemail: voicemail, endpoint: endpoint, draft: draft)
  }

  private func name(_ item: CopyEndpoint) -> String { catalog.name(item) }
}

@MainActor
struct CopyRouteCatalog {
  let vm: RelayViewModel
  let voicemail: VoicemailGmailController
  let endpoint: CopyEndpoint
  let draft: MultiRelayConfig

  func name(_ item: CopyEndpoint) -> String {
    switch item {
    case .google(let id):
      if id == "primary" { return vm.config.userEmail + " · Primary" }
      return vm.googleDestinations.first { $0.id.uuidString == id }?.config.userEmail
        ?? "Google account"
    case .storage(let id):
      guard let destination = draft.destinations.first(where: { $0.id == id }) else {
        return "Missing storage"
      }
      return draft.storageLabel(destination)
    case .contacts: return "Contacts"
    case .messages: return "Messages"
    case .voicemail: return "Voicemail"
    default: return item.archiveSource?.rawValue ?? ""
    }
  }

  func choices(in config: MultiRelayConfig, includeImpacted: Bool = false) -> [RouteChoice] {
    var rows: [RouteChoice] = []
    func add(
      _ source: CopyEndpoint, _ destination: CopyEndpoint, scope: String, configured: Bool,
      target: EditorTarget, issues: [String], google: Bool = false
    ) {
      guard
        source == endpoint || destination == endpoint
          || (includeImpacted && configured)
      else { return }
      let route = CopyRoute(from: source, to: destination)
      guard route.action != nil else { return }
      let from = name(source)
      let to = name(destination)
      let restrictions = config.routePolicy.blockers(for: route).map { reason in
        switch reason {
        case .incompatible: "These connections cannot exchange this content."
        case .readDisabled: "Read from \(from) is off."
        case .writeDisabled: "Write to \(to) is off."
        case .sourceRefusal: "\(from) blocks \(to)."
        case .destinationRefusal: "\(to) refuses \(from)."
        case .paused: "Manually paused. Resume when ready."
        }
      }
      rows.append(
        RouteChoice(
          id: route, title: from + " → " + to, scope: scope, configured: configured,
          blockers: restrictions + issues, target: target, google: google,
          paused: config.routePolicy.paused.contains(route)))
    }
    for storage in config.destinations {
      let connection = CopyEndpoint.storage(storage.id)
      let issues = storage.enabled ? [] : ["Enable this storage connection."]
      for source in ArchiveSource.allCases where source.accepts(storage.kind) {
        let selected = config.routes(source, to: storage.id)
        let blockers = config.archiveIssues(
          for: source, storage: storage, backupPaused: vm.photosBackupPaused,
          canReadPhotos: vm.photosAuthorization.canReadAssets)
        add(
          source.endpoint, connection,
          scope: source == .photos
            ? (config.photos.liveWatchEnabled
              ? "Photo library · Watch for changes" : "Photo library · Manual backup")
            : "Manual backup · " + storage.kind.displayName,
          configured: selected,
          target: storage.enabled
            ? EditorTarget(archive: source, storageID: storage.id)
            : EditorTarget(.destinations, storage.id),
          issues: blockers)
      }
      if storage.kind == .immich {
        let scope = [
          storage.immichTwoWayImportNewAssets ? "New media" : nil,
          storage.immichTwoWayFavorites ? "Favorites" : nil,
          storage.immichTwoWayAlbums ? "Albums" : nil,
          storage.immichTwoWayDatesAndLocations ? "Dates and locations" : nil,
        ].compactMap { $0 }.joined(separator: ", ")
        add(
          connection, .photos, scope: scope.isEmpty ? "Choose what to import" : "Manual · " + scope,
          configured: storage.hasImportScope, target: EditorTarget(.destinations, storage.id),
          issues: issues)
      }
    }
    func google(
      _ id: String, _ settings: RelayConfig, enabled: Bool, connected: Bool,
      voicemailSelected: Bool? = nil
    ) {
      let account = CopyEndpoint.google(id)
      let target = EditorTarget(.messagesGmail, id)
      func issues(_ source: CopyEndpoint, to destination: CopyEndpoint? = nil) -> [String] {
        config.googleIssues(
          for: CopyRoute(from: source, to: destination ?? account), enabled: enabled,
          connected: connected, settings: settings)
      }
      var messageScope = settings
      messageScope.enableContactEnrichmentSync = false
      add(
        .messages, account, scope: messageScope.sourceSummary,
        configured: settings.relayIMessages || settings.relaySMS, target: target,
        issues: issues(.messages),
        google: true)
      add(
        .contacts, account, scope: "Google Contacts",
        configured: settings.enableContactEnrichmentSync,
        target: target, issues: issues(.contacts), google: true)
      add(
        .voicemail, account, scope: settings.voicemailLabel,
        configured: voicemailSelected
          ?? voicemail.isEnabled(email: settings.userEmail, accountID: id), target: target,
        issues: issues(.voicemail), google: true)
      if id == "primary" && settings.enableTwoWayContactSync {
        add(
          account, .contacts, scope: "Google Contacts changes",
          configured: settings.enableContactEnrichmentSync,
          target: target, issues: issues(account, to: .contacts), google: true)
      }
    }
    if vm.isSignedIn || !vm.config.userEmail.isEmpty {
      google("primary", vm.config, enabled: !vm.isPaused, connected: vm.isSignedIn)
    }
    for account in vm.googleDestinations {
      google(
        account.id.uuidString, account.config, enabled: account.isEnabled,
        connected: vm.googleConnected.contains(account.id),
        voicemailSelected: voicemail.selection(for: account).hasVoicemail)
    }
    return rows
  }
}

extension CopyRouteEditor {
  private func routeRow(_ choice: RouteChoice) -> some View {
    let route = choice.id
    return VStack(alignment: .leading, spacing: 8) {
      HStack {
        if let source = route.from.archiveSource, case .storage(let id) = route.to {
          Toggle(
            choice.title,
            isOn: Binding(
              get: { draft.routes(source, to: id) },
              set: { draft.setRoute($0, from: source, to: id) })
          )
          .font(.headline)
        } else {
          Text(choice.title).font(.headline)
        }
        Spacer()
        Text(choice.summary).foregroundStyle(choice.blockers.isEmpty ? Color.secondary : .orange)
      }
      Text(choice.scope).font(.callout).foregroundStyle(.secondary)
      ForEach(choice.blockers, id: \.self) { issue in
        Label(issue, systemImage: "exclamationmark.circle").font(.callout)
      }
      DisclosureGroup(
        "Permissions at both ends",
        isExpanded: Binding(
          get: { openPermissions.contains(route) },
          set: { expanded in
            if expanded { openPermissions.insert(route) } else { openPermissions.remove(route) }
          })
      ) {
        VStack(alignment: .leading, spacing: 8) {
          Text(
            "Read from and Write to affect all routes for that connection. The last two switches affect only this direction."
          )
          .font(.caption).foregroundStyle(.secondary)
          permission("Read from " + name(route.from), key: \.readDisabled, route.from)
          permission("Write to " + name(route.to), key: \.writeDisabled, route.to)
          permission(name(route.from) + " allows " + name(route.to), key: \.sourceRefusals, route)
          permission(
            name(route.to) + " accepts " + name(route.from), key: \.destinationRefusals, route)
        }.padding(.vertical, 6)
      }
      if case .storage(let id) = route.from,
        let index = draft.destinations.firstIndex(where: { $0.id == id })
      {
        importControls(index, route: route)
      }
      HStack {
        if choice.configured {
          Button(draft.routePolicy.paused.contains(route) ? "Resume route" : "Pause route") {
            if draft.routePolicy.paused.contains(route) {
              draft.routePolicy.paused.remove(route)
            } else {
              draft.routePolicy.paused.insert(route)
            }
          }
        }
        if let open {
          Button(choice.google ? "Edit account and scope…" : "Open settings…") {
            dismiss()
            open(choice.target)
          }.disabled(draft != original)
        }
      }
    }
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    .overlay(
      RoundedRectangle(cornerRadius: 8).stroke(Color(nsColor: .separatorColor).opacity(0.55)))
  }

  private func importControls(_ index: Int, route: CopyRoute) -> some View {
    let id = draft.destinations[index].id
    return VStack(alignment: .leading, spacing: 8) {
      Toggle(
        "Import new photos and videos", isOn: $draft.destinations[index].immichTwoWayImportNewAssets
      )
      Toggle("Favorites", isOn: $draft.destinations[index].immichTwoWayFavorites)
      Toggle("Albums", isOn: $draft.destinations[index].immichTwoWayAlbums)
      Toggle("Dates and locations", isOn: $draft.destinations[index].immichTwoWayDatesAndLocations)
      if draft.destinations[index].hasImportScope && draft.routes(.photos, to: id) {
        Picker(
          "Preferred library",
          selection: Binding(
            get: { draft.routePolicy.preferredLibrary(for: id) },
            set: { draft.routePolicy.preferredLibraries[id] = $0 }
          )
        ) {
          Text("Apple Photos").tag(PreferredLibrary.applePhotos)
          Text(name(route.from)).tag(PreferredLibrary.immich)
        }
        Text(
          "If both libraries edit the same field, use this version. Deletions stay in their original library."
        )
        .font(.caption).foregroundStyle(.secondary)
      }
      if draft.destinations[index].hasImportScope {
        Button("Run manual import") { vm.runImmichTwoWaySync(from: id) }
          .disabled(
            draft != original || vm.isRunningPhotosTask || draft.activeImport(from: id) == nil)
        if vm.isRunningPhotosTask { Text(vm.photosTaskMessage).font(.caption) }
      }
    }
  }

  private func routeReview(_ rows: [RouteChoice]) -> RouteReview {
    RouteReview(
      before: catalog.choices(in: original, includeImpacted: true), after: rows, original: original,
      draft: draft, endpoint: endpoint, backupPaused: vm.photosBackupPaused, name: name)
  }
}
