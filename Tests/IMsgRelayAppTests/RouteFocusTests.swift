import IMsgRelayCore
import RelayCore
import Testing

@testable import IMsgRelayApp

struct RouteFocusTests {
  private func choice(_ route: CopyRoute, paused: Bool = false, issues: [String] = [])
    -> RouteChoice
  {
    RouteChoice(
      id: route, title: "Same name", scope: "Same label", configured: true,
      blockers: (paused ? ["Manually paused."] : []) + issues, target: EditorTarget(.archiveFlows),
      google: false, paused: paused)
  }

  @Test func archiveNavigationPreservesSourceAndSelectedCopyByID() throws {
    let target = EditorTarget(archive: .photos, storageID: "last")
    let focus = try #require(target.archive)
    #expect(target.section == .archiveFlows)
    #expect(target != EditorTarget(archive: .photos, storageID: "first"))
    #expect(focus.route(for: .photos) == CopyRoute(from: .photos, to: .storage("last")))
    #expect(focus.route(for: .notes) == nil)
    var draft = MultiRelayConfig()
    draft.destinations = ["first", "last"].map {
      DestinationConfig(id: $0, name: "Same label", kind: .localVolume)
    }
    draft.selectPrimary("first", for: .photos)
    draft.setRoute(true, from: .photos, to: "last")
    let baseline = draft
    #expect(focus.additionalCopy(for: .photos, in: draft)?.id == "last")
    #expect(focus.additionalCopy(for: .notes, in: draft) == nil)
    #expect(draft == baseline)
    draft.setRoute(false, from: .photos, to: "last")
    #expect(focus.additionalCopy(for: .photos, in: draft)?.id == "last")
    draft.selectPrimary("last", for: .photos)
    #expect(focus.additionalCopy(for: .photos, in: draft) == nil)
    draft.destinations.removeLast()
    #expect(focus.additionalCopy(for: .photos, in: draft) == nil)
  }

  @Test func missingStorageStillOpensTheSelectedSourceFirst() throws {
    for source in ArchiveSource.allCases {
      let focus = try #require(EditorTarget(archive: source).archive)
      #expect(focus.sources.first == source)
      #expect(Array(focus.sources.dropFirst()) == ArchiveSource.allCases.filter { $0 != source })
      #expect(focus.route(for: source) == nil)
    }
    #expect(EditorTarget(.archiveFlows).archive == nil)
  }

  @Test func unavailablePrimaryIsIdentifiedWithoutChoosingReplacementStorage() {
    var draft = MultiRelayConfig()
    draft.destinations = [
      DestinationConfig(id: "library", name: "Library", kind: .immich),
      DestinationConfig(id: "backup", name: "Backup", kind: .localVolume),
    ]
    draft.additionalSources.notesDestinationID = "missing"
    #expect(draft.unavailableStorageLabel(for: .notes) == "Missing destination")
    #expect(draft.primaryID(for: .notes) == "missing")
    draft.additionalSources.notesDestinationID = "library"
    #expect(draft.unavailableStorageLabel(for: .notes) == "Incompatible storage")
    draft.selectPrimary("backup", for: .notes)
    #expect(draft.unavailableStorageLabel(for: .notes) == nil)
    draft.destinations[1].enabled = false
    #expect(draft.unavailableStorageLabel(for: .notes) == nil)
    #expect(draft.primaryID(for: .notes) == "backup")
  }

  @Test func onlyACleanBackfillResumesAfterTheLastThrottleClears() {
    var config = MultiRelayConfig()
    config.destinations = [DestinationConfig(id: "drive", name: "Storage", kind: .localVolume)]
    config.selectPrimary("drive", for: .photos)
    config.setArchiveEnabled(true, for: .photos)
    config.throttle.pauseInLowPowerMode = true
    config.throttle.pauseOnBatteryPower = true
    config.throttle.quietHoursEnabled = false
    func ready(
      _ state: PipelineState, saved: Bool = true, paused: Bool = false,
      busy: Bool = false, authorized: Bool = true, battery: Bool = false, lowPower: Bool = false
    ) -> Bool {
      PhotosThrottleWait(afterBackfill: state).canResume(
        saved: saved, paused: paused, busy: busy, authorized: authorized, config: config,
        activeLimit: SystemPowerMonitor.activePauseState(
          for: config.throttle, isOnBatteryOverride: battery, isLowPowerOverride: lowPower))
    }
    for state in [PipelineState.pausedPower, .pausedSchedule] {
      #expect(!ready(state, battery: true))
      #expect(!ready(state, lowPower: true))
      #expect(!ready(state, paused: true))
      #expect(!ready(state, busy: true))
      #expect(!ready(state, authorized: false))
      #expect(!ready(state, saved: false))
      config.routePolicy.writeDisabled.insert(.storage("drive"))
      #expect(!ready(state))
      config.routePolicy.writeDisabled.remove(.storage("drive"))
      #expect(ready(state))
    }
    for state in [PipelineState.idle, .running, .paused, .error, .destinationOffline] {
      #expect(!ready(state))
    }
    #expect(
      !PhotosThrottleWait(afterBackfill: .pausedPower).canResume(
        saved: true, paused: false, busy: false, authorized: true, config: config,
        activeLimit: .pausedSchedule))
    config.setArchiveEnabled(false, for: .photos)
    #expect(!ready(.pausedSchedule))
  }

  @Test func automaticBackupInterruptionsHaveDistinctGuidance() {
    #expect(PipelineState.pausedPower.backupInterruption?.badge == "Power settings")
    #expect(PipelineState.pausedSchedule.backupInterruption?.badge == "Quiet Hours")
    #expect(
      PipelineState.pausedDiskFull.backupInterruption?.guidance.contains("free space") == true)
    #expect(PipelineState.destinationOffline.backupInterruption?.badge == "Check storage")
    for state in [PipelineState.idle, .running, .syncing, .paused] {
      #expect(state.backupInterruption == nil)
    }
  }

  @Test func picksTheExactDirectionWithoutDisturbingOtherRows() {
    let storage = CopyEndpoint.storage("both")
    let outgoing = CopyRoute(from: .photos, to: storage)
    let incoming = CopyRoute(from: storage, to: .photos)
    let routes = [outgoing, incoming, CopyRoute(from: .photos, to: .storage("other"))]
    let rows = routes.map { choice($0) }
    #expect(rows.prioritizing(incoming).map(\.id) == [incoming, outgoing, routes[2]])
    #expect(rows.prioritizing(outgoing).map(\.id) == routes)
    #expect(rows.prioritizing(nil).map(\.id) == routes)
    #expect(rows.prioritizing(CopyRoute(from: .notes, to: storage)).map(\.id) == routes)
    #expect(rows.map(\.id) == routes)
  }

  @Test func keepsEachAccountAndSourceSeparate() {
    let accounts = (0..<100).map { CopyEndpoint.google(String($0)) }
    let rows = accounts.flatMap { account in
      [CopyEndpoint.messages, .voicemail, .contacts].map {
        choice(CopyRoute(from: $0, to: account))
      }
    }
    let target = CopyRoute(from: .voicemail, to: accounts[98])
    let result = rows.prioritizing(target)
    #expect(result.first?.id == target)
    #expect(result.dropFirst().map(\.id) == rows.map(\.id).filter { $0 != target })
    #expect(result.count == 300)
  }

  @Test func distinguishesManualPauseFromOtherBlockers() {
    let route = CopyRoute(from: .storage("library"), to: .photos)
    #expect(choice(route).summary == "Manual")
    #expect(choice(route, paused: true).summary == "Paused")
    #expect(choice(route, paused: true, issues: ["Storage off"]).summary == "Blocked")
    #expect(choice(route, issues: ["Storage off"]).summary == "Blocked")
  }
}

extension RouteFocusTests {
  @Test func labelUsesOnlyTheNecessarySuffixForDuplicateNames() {
    var config = MultiRelayConfig(destinations: [
      .init(id: "storage-012", name: "Library", kind: .immich),
      .init(id: "storage-013", name: "Library", kind: .localVolume),
      .init(id: "drive", name: "Backup", kind: .localVolume),
    ])
    let labels = config.destinations.map(config.storageLabel)
    #expect(labels == ["Library · storage-012", "Library · storage-013", "Backup"])
    config.destinations.reverse()
    #expect(config.destinations.map(config.storageLabel) == Array(labels.reversed()))
  }

  @Test func opensOnlyThePermissionControlsThatCanResolveTheSelectedRoute() {
    let library = CopyEndpoint.storage("library")
    let backup = CopyRoute(from: .photos, to: library)
    let inbound = CopyRoute(from: library, to: .photos)
    var policy = CopyRoutePolicy()
    policy.paused.insert(backup)
    #expect(!policy.needsPermissionReview(backup))
    policy.sourceRefusals.insert(backup)
    #expect(policy.needsPermissionReview(backup))
    #expect(!policy.needsPermissionReview(inbound))
    policy.sourceRefusals.remove(backup)
    policy.writeDisabled.insert(library)
    #expect(policy.needsPermissionReview(backup))
    #expect(!policy.needsPermissionReview(inbound))
    #expect(policy.needsPermissionReview(CopyRoute(from: .notes, to: library)))
  }

  @Test func aPauseWithOtherIssuesIsBlockedFromEitherEnd() {
    var config = MultiRelayConfig(destinations: [
      .init(id: "drive", name: "Backup", kind: .localVolume)
    ])
    config.selectPrimary("drive", for: .photos)
    config.photos.enabled = true
    let route = CopyRoute(from: .photos, to: .storage("drive"))
    config.routePolicy.paused.insert(route)
    func status(backupPaused: Bool = false, canRead: Bool = true) -> String? {
      let issues = config.archiveIssues(
        for: .photos, storage: config.destinations[0], backupPaused: backupPaused,
        canReadPhotos: canRead)
      return config.routePolicy.restrictionStatus(for: route, issues: issues)
    }
    #expect(status() == "Paused")
    #expect(status(backupPaused: true) == "Blocked")
    #expect(status(canRead: false) == "Blocked")
    config.destinations[0].enabled = false
    #expect(status() == "Blocked")
    config.destinations[0].enabled = true
    config.photos.enabled = false
    #expect(status() == "Blocked")
    config.photos.enabled = true
    config.routePolicy.paused.remove(route)
    #expect(status() == nil)
    config.routePolicy.destinationRefusals.insert(route)
    #expect(status() == "Blocked")
  }

  @Test func secondaryCopiesNeedACompatiblePrimaryButNotAnActiveOne() {
    var config = MultiRelayConfig(destinations: [
      .init(id: "a", name: "A", kind: .localVolume),
      .init(id: "b", name: "B", kind: .localVolume),
      .init(id: "c", name: "C", kind: .immich),
    ])
    config.selectPrimary("a", for: .notes)
    config.setRoute(true, from: .notes, to: "b")
    config.setArchiveEnabled(true, for: .notes)
    config.destinations[0].enabled = false
    for id in ["a", "missing", "c"] {
      config.additionalSources.notesDestinationID = id
      let issues = config.archiveIssues(
        for: .notes, storage: config.destinations[1], backupPaused: true, canReadPhotos: false)
      #expect(issues.isEmpty == (id == "a"))
      #expect(issues.isEmpty == config.activeDestinations(for: .notes).contains { $0.id == "b" })
    }
  }

  @Test func voicemailRequirementsStayIndependentOfMessageDelivery() {
    var config = MultiRelayConfig()
    config.messagesGmailEnabled = true
    var settings = GoogleDestination.defaultConfig
    settings.gmailTransport = .imapAppPassword
    func issues(_ source: CopyEndpoint) -> [String] {
      config.googleIssues(
        for: CopyRoute(from: source, to: .google("extra")), enabled: true,
        connected: true, settings: settings)
    }
    for (host, port) in [
      ("imap.googlemail.com", 993), ("imap.gmail.com", 1234), ("mail.example.invalid", 993),
    ] {
      settings.imapHost = host
      settings.imapPort = port
      #expect(issues(.messages).isEmpty)
      #expect(issues(.voicemail).contains { $0.contains("imap.gmail.com") })
    }
    settings.imapHost = "IMAP.GMAIL.COM"
    settings.imapPort = 993
    #expect(issues(.voicemail).isEmpty)
    #expect(settings.voicemailTransportIssue(primary: true) != nil)
    settings.gmailTransport = .gmailAPI
    #expect(settings.voicemailTransportIssue(primary: true) == nil)
    settings.voicemailLabel = ""
    #expect(!issues(.voicemail).isEmpty)
    #expect(issues(.messages).isEmpty)
  }

  @Test func contactImportDoesNotClaimToRunWhenExportIsBlocked() {
    let account = CopyEndpoint.google("primary")
    let inbound = CopyRoute(from: account, to: .contacts)
    let outbound = CopyRoute(from: .contacts, to: account)
    var config = MultiRelayConfig()
    config.messagesGmailEnabled = true
    func issues(_ route: CopyRoute) -> [String] {
      config.googleIssues(for: route, enabled: true, connected: true, settings: RelayConfig())
    }
    #expect(issues(inbound).isEmpty)
    config.routePolicy.paused.insert(outbound)
    #expect(issues(inbound).count == 1)
    #expect(
      config.routePolicy.restrictionStatus(for: inbound, issues: issues(inbound)) == "Blocked")
    #expect(
      config.routePolicy.restrictionStatus(for: outbound, issues: issues(outbound)) == "Paused")
    config.routePolicy.paused.remove(outbound)
    config.routePolicy.sourceRefusals.insert(outbound)
    #expect(!issues(inbound).isEmpty)
    #expect(issues(CopyRoute(from: .messages, to: account)).isEmpty)
    config.routePolicy.sourceRefusals.remove(outbound)
    #expect(issues(inbound).isEmpty)
    #expect(config.routePolicy.restrictionStatus(for: inbound, issues: []) == nil)
  }
}
