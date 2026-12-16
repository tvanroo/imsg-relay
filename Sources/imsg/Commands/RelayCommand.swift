import AdditionalSourcesCore
import Commander
import Foundation
import IMsgCore
import IMsgRPC
import IMsgRelayCore
import PhotosRelayCore
import RelayCore

enum RelayCommand {
  static let spec = CommandSpec(
    name: "relay",
    abstract: "Relay iMessages/SMS to Gmail and archive Apple Photos / sources to NAS & backups",
    discussion: """
      Actions:
        auth             Authenticate with Google via browser OAuth PKCE
        run              Run live iMessage -> Gmail relay watcher
        backfill         Import historical messages since --since YYYY-MM-DD
        contacts-sync    Run light 1-way Apple Contacts -> Google Contacts enrichment
        smoke-test       Verify live OAuth, Gmail 2-message threading, and People API
        status           Show relay authentication, database, and LaunchAgent status
        install-agent    Install & load macOS LaunchAgent for background execution
        uninstall-agent  Unload & remove macOS LaunchAgent
        photos <subaction>   Apple Photos -> Archive (pilot | verify | status | backfill | reconcile | restore-verify | two-way-sync)
        sources <subaction>  Additional Apple Sources (run | status)
        discover             Probe an endpoint (--probe HOST) or scan LAN/Tailscale/Bonjour services
      """,
    signature: CommandSignatures.withRuntimeFlags(
      CommandSignature(
        arguments: [
          .make(
            label: "action",
            help:
              "action: auth | run | backfill | contacts-sync | smoke-test | status | install-agent | uninstall-agent | photos | sources | discover",
            isOptional: false
          ),
          .make(
            label: "subaction",
            help:
              "subaction for photos/sources (e.g. pilot, verify, status, backfill, reconcile, restore-verify, run)",
            isOptional: true
          ),
        ],
        options: CommandSignatures.baseOptions() + [
          .make(label: "clientID", names: [.long("client-id")], help: "Google OAuth Client ID"),
          .make(
            label: "clientSecret", names: [.long("client-secret")],
            help: "Google OAuth Client Secret (stored in Keychain)"),
          .make(
            label: "since", names: [.long("since")],
            help: "Backfill start date (YYYY-MM-DD or ISO8601)"),
          .make(
            label: "days", names: [.long("days")],
            help: "Backfill last N days (alternative to --since)"),
          .make(
            label: "album", names: [.long("album")], help: "Photos album name for pilot/filter"),
          .make(label: "dest", names: [.long("dest")], help: "Archive destination root directory"),
          .make(
            label: "destID", names: [.long("dest-id")],
            help: "Configured destination ID from ~/.config/mac-relay/config.json"),
          .make(
            label: "endpoint", names: [.long("endpoint")],
            help:
              "Comma-separated failover share URL(s), e.g. nfs://192.0.2.10/export/photos,nfs://100.64.0.10/export/photos"
          ),
          .make(
            label: "immichURL", names: [.long("immich-url")],
            help:
              "Comma-separated Immich server URL(s), e.g. http://192.0.2.10:2283,https://immich.example.ts.net"
          ),
          .make(
            label: "immichAPIKeyEnv", names: [.long("immich-api-key-env")],
            help:
              "Environment variable containing Immich API key when using --immich-url (default: IMMICH_API_KEY)"
          ),
          .make(
            label: "subpath", names: [.long("subpath")],
            help: "Relative archive subfolder inside mounted share (e.g. mac-relay-archive)"),
          .make(
            label: "snapshot", names: [.long("snapshot")],
            help: "NAS snapshot root path for restore-verify"),
          .make(
            label: "independentCopy", names: [.long("independent-copy")],
            help: "Independent secondary copy root path for restore-verify"),
          .make(
            label: "sample", names: [.long("sample")],
            help: "Sample asset count for restore-verify (default: 5)"),
          .make(
            label: "batchSize", names: [.long("batch-size")],
            help: "Bounded backfill batch size (default: 50)"),
          .make(
            label: "service", names: [.long("service")],
            help: "Service filter for `discover`: all | immich | smb | nfs | s3 (default: all)"),
          .make(
            label: "probe", names: [.long("probe")],
            help: "Smart-probe a single Immich host/IP/URL (auto-detects http/https & ports)"),
        ],
        flags: [
          .make(
            label: "dryRun", names: [.long("dry-run")],
            help: "Preview actions without writing to Google"),
          .make(
            label: "requireNetworkMount", names: [.long("require-network-mount")],
            help: "Fail closed unless destination is mounted on a network filesystem (smbfs/nfs)"),
          .make(
            label: "allowCloudDownload", names: [.long("allow-cloud-download")],
            help: "Allow downloading cloud-only Photos resources during export"),
          .make(
            label: "extendedPorts", names: [.long("extended-ports")],
            help: "Also scan non-standard service ports (3001, 8080, 8443, 9001) during `discover`"),
          .make(
            label: "allowSelfSignedTLS", names: [.long("allow-self-signed-tls")],
            help: "Trust self-signed HTTPS certificates when probing or scanning"),
        ]
      )
    ),
    usageExamples: [
      "imsg relay auth --client-id YOUR_CLIENT_ID.apps.googleusercontent.com",
      "imsg relay run --dry-run",
      "imsg relay backfill --days 30",
      "imsg relay contacts-sync --dry-run",
      "imsg relay status",
      "imsg relay photos pilot --album Pilot --dest /Volumes/Archive/Photos --require-network-mount",
      "imsg relay photos verify --dest /Volumes/Archive/Photos",
      "imsg relay photos reconcile --dest /Volumes/Archive/Photos",
      "imsg relay photos restore-verify --snapshot /Volumes/Archive/Photos --independent-copy /Volumes/BackupDrive/Photos --sample 5",
      "imsg relay discover --service immich",
      "imsg relay discover --probe 192.0.2.10:3001",
    ]
  ) { values, runtime in
    try await run(values: values, runtime: runtime)
  }

  static func run(values: ParsedValues, runtime: RuntimeOptions) async throws {
    let action = (values.positional.first ?? "").lowercased()
    let configStore = RelayConfigStore()
    var config = try configStore.load()
    if let dbOverride = values.option("db"), !dbOverride.isEmpty {
      config.messagesDBPath = dbOverride
    }
    let dryRunFlag = values.flag("dryRun")
    if dryRunFlag {
      config.dryRun = true
    }

    let oauth = GoogleOAuthClient()

    switch action {
    case "auth":
      if let cid = values.option("clientID"), !cid.isEmpty {
        config.oauthClientID = cid
      }
      guard !config.oauthClientID.isEmpty else {
        throw ParsedValuesError.invalidOption(
          "client-id (pass --client-id or configure it in \(RelayPaths.configFile.path))")
      }
      let secret = values.option("clientSecret")
      #if os(macOS)
        StdoutWriter.writeLine("Opening browser for Google OAuth sign-in...")
        let (email, _) = try await oauth.authorizeInteractive(
          clientID: config.oauthClientID,
          clientSecret: secret,
          expectedEmail: config.userEmail.isEmpty ? nil : config.userEmail,
          excludedEmails: try GoogleDestinationsStore().load().map { $0.config.userEmail }
        )
        if !email.isEmpty {
          config.userEmail = email
        }
        try configStore.save(config)
        StdoutWriter.writeLine(
          "Authenticated successfully as \(config.userEmail.isEmpty ? "(unknown email)" : config.userEmail)."
        )
      #else
        StdoutWriter.writeLine("Interactive browser OAuth is only supported on macOS.")
      #endif

    case "status":
      let signedIn = await oauth.isSignedIn()
      let relayStore = try RelayStore()
      let stats = try relayStore.statsSnapshot()
      let agentInstalled = LaunchAgentManager().isInstalled()
      let formatter = ISO8601DateFormatter()
      let lastSyncStr = stats.lastRelayedAt.map { formatter.string(from: $0) } ?? "never"

      StdoutWriter.writeLine("Config:         \(RelayPaths.configFile.path)")
      StdoutWriter.writeLine(
        "Account:        \(config.userEmail.isEmpty ? "(not set)" : config.userEmail) [\(config.accountType.displayName)]"
      )
      StdoutWriter.writeLine("OAuth SignedIn: \(signedIn ? "yes" : "no")")
      StdoutWriter.writeLine(
        "Root Label:     \(config.rootLabel) (skipInbox=\(config.skipInbox), markAsRead=\(config.markAsRead))"
      )
      StdoutWriter.writeLine("Relayed Msgs:   \(stats.totalRelayedMessages)")
      StdoutWriter.writeLine("Tracked Chats:  \(stats.trackedThreads)")
      StdoutWriter.writeLine("Synced Contacts:\(stats.syncedContacts)")
      StdoutWriter.writeLine("Last ROWID:     \(stats.lastRowID)")
      StdoutWriter.writeLine("Last Relayed:   \(lastSyncStr)")
      StdoutWriter.writeLine("LaunchAgent:    \(agentInstalled ? "installed" : "not installed")")

    case "run":
      let dbPath = config.messagesDBPath ?? MessageStore.defaultPath
      let messageStore = try MessageStore(path: dbPath)
      let relayStore = try RelayStore()
      let gmail = LiveGmailClient(oauth: oauth)
      let people = LivePeopleClient(oauth: oauth)
      let service = RelayService(
        messageStore: messageStore,
        relayStore: relayStore,
        gmailClient: gmail,
        peopleClient: people,
        config: config,
        onEvent: { event in
          let ts = ISO8601DateFormatter().string(from: event.timestamp)
          StdoutWriter.writeLine("[\(ts)] [\(event.level.rawValue.uppercased())] \(event.summary)")
        }
      )
      await service.start()
      // Keep running until cancelled (SIGINT / SIGTERM)
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 1_000_000_000)
      }
      await service.stop()

    case "backfill":
      let sinceDate = try parseSinceDate(
        sinceOption: values.option("since"),
        daysOption: values.option("days")
      )
      let dbPath = config.messagesDBPath ?? MessageStore.defaultPath
      let messageStore = try MessageStore(path: dbPath)
      let relayStore = try RelayStore()
      let gmail = LiveGmailClient(oauth: oauth)
      let people = LivePeopleClient(oauth: oauth)
      let service = RelayService(
        messageStore: messageStore,
        relayStore: relayStore,
        gmailClient: gmail,
        peopleClient: people,
        config: config,
        onEvent: { event in
          StdoutWriter.writeLine("[\(event.level.rawValue.uppercased())] \(event.summary)")
        }
      )
      let summary = try await service.runBackfill(since: sinceDate)
      StdoutWriter.writeLine(
        "Backfill finished: scanned=\(summary.scannedMessages), relayed=\(summary.relayedEmails), skipped=\(summary.skippedMessages)"
      )

    case "contacts-sync":
      let dbPath = config.messagesDBPath ?? MessageStore.defaultPath
      let messageStore = try MessageStore(path: dbPath)
      let relayStore = try RelayStore()
      let gmail = LiveGmailClient(oauth: oauth)
      let people = LivePeopleClient(oauth: oauth)
      let service = RelayService(
        messageStore: messageStore,
        relayStore: relayStore,
        gmailClient: gmail,
        peopleClient: people,
        config: config
      )
      let report = try await service.runContactSync(dryRun: dryRunFlag || config.dryRun)
      StdoutWriter.writeLine(
        "Contacts Sync\(report.dryRun ? " (DRY-RUN)" : ""): \(report.appendedCount) appended, \(report.createdCount) created, \(report.skippedCount) skipped"
      )
      for actionItem in report.actions {
        if case .skip = actionItem { continue }
        StdoutWriter.writeLine("  - \(actionItem.summary)")
      }

    case "smoke-test":
      let gmail = LiveGmailClient(oauth: oauth)
      let people = LivePeopleClient(oauth: oauth)
      let userEmail = config.userEmail.isEmpty ? "me@imessage.local" : config.userEmail

      StdoutWriter.writeLine("1/3 Checking Gmail labels...")
      let labels = try await gmail.ensureLabels(
        names: [config.rootLabel], clientID: config.oauthClientID)
      guard let rootLabelID = labels[config.rootLabel] else {
        throw GmailClientError.invalidResponse
      }
      StdoutWriter.writeLine("    OK: label '\(config.rootLabel)' -> \(rootLabelID)")

      StdoutWriter.writeLine("2/3 Testing 2-message threaded Gmail insert...")
      let runID = UUID().uuidString.prefix(8)
      let msg1ID = "<imsg.smoke1.\(runID)@imessage.local>"
      let msg2ID = "<imsg.smoke2.\(runID)@imessage.local>"
      let subject = "iMessage Relay Smoke Test (\(runID))"
      let now = EmailBuilder.rfc2822Date(Date())

      let mime1 = Data(
        """
        From: "iMsg Relay Test" <test@imessage.local>\r
        To: \(userEmail)\r
        Subject: \(subject)\r
        Date: \(now)\r
        Message-ID: \(msg1ID)\r
        MIME-Version: 1.0\r
        Content-Type: text/plain; charset="UTF-8"\r
        \r
        Smoke test message 1 of 2 (thread start).\r
        """.utf8)

      let res1 = try await gmail.importMessage(
        rawMime: mime1,
        labelIDs: [rootLabelID],
        threadID: nil,
        clientID: config.oauthClientID
      )
      StdoutWriter.writeLine("    OK: msg1 id=\(res1.messageID) threadId=\(res1.threadID)")

      let mime2 = Data(
        """
        From: \(userEmail)\r
        To: "iMsg Relay Test" <test@imessage.local>\r
        Subject: \(subject)\r
        Date: \(now)\r
        Message-ID: \(msg2ID)\r
        In-Reply-To: \(msg1ID)\r
        References: \(msg1ID)\r
        MIME-Version: 1.0\r
        Content-Type: text/plain; charset="UTF-8"\r
        \r
        Smoke test message 2 of 2 (reply in same thread).\r
        """.utf8)

      let res2 = try await gmail.importMessage(
        rawMime: mime2,
        labelIDs: [rootLabelID],
        threadID: res1.threadID,
        clientID: config.oauthClientID
      )
      let sameThread = (res2.threadID == res1.threadID)
      StdoutWriter.writeLine(
        "    OK: msg2 id=\(res2.messageID) threadId=\(res2.threadID) (sameThread=\(sameThread))")
      guard sameThread else {
        throw GmailClientError.httpError(
          500, "Expected msg2 threadId \(res1.threadID), got \(res2.threadID)")
      }

      StdoutWriter.writeLine("3/3 Checking Google People API...")
      let connections = try await people.listConnections(clientID: config.oauthClientID)
      StdoutWriter.writeLine("    OK: People API accessible (\(connections.count) contacts loaded)")
      StdoutWriter.writeLine("ALL SMOKE TESTS PASSED.")

    case "install-agent":
      let executablePath = CommandLine.arguments.first ?? "/usr/local/bin/imsg"
      let resolved = URL(fileURLWithPath: executablePath).standardizedFileURL.path
      try LaunchAgentManager().install(programArguments: [resolved, "relay", "run"])
      config.launchAtLogin = true
      try configStore.save(config)
      StdoutWriter.writeLine("Installed LaunchAgent at \(RelayPaths.launchAgentPlist.path)")

    case "uninstall-agent":
      try LaunchAgentManager().uninstall()
      config.launchAtLogin = false
      try configStore.save(config)
      StdoutWriter.writeLine("Removed LaunchAgent \(RelayPaths.launchAgentPlist.path)")

    case "photos":
      try await runPhotosSubcommand(values: values, runtime: runtime)

    case "sources":
      try await runSourcesSubcommand(values: values, runtime: runtime)

    case "discover":
      try await runDiscoverSubcommand(values: values, runtime: runtime)

    default:
      throw ParsedValuesError.invalidOption(
        "action '\(action)' (expected: auth, run, backfill, contacts-sync, smoke-test, status, install-agent, uninstall-agent, photos, sources, discover)"
      )
    }
  }

  private static func runPhotosSubcommand(values: ParsedValues, runtime: RuntimeOptions)
    async throws
  {
    let subaction = (values.argument(1) ?? "status").lowercased()
    let multiStore = MultiRelayConfigStore()
    var multiConfig = try multiStore.load()

    let selectedDestCfg: DestinationConfig?
    if let explicitID = values.option("destID"), !explicitID.isEmpty {
      selectedDestCfg = multiConfig.destinations.first { $0.id == explicitID }
    } else if let pid = multiConfig.photos.primaryDestinationID {
      selectedDestCfg = multiConfig.destinations.first { $0.id == pid }
    } else {
      selectedDestCfg = multiConfig.destinations.first
    }

    let immichURLOption = values.option("immichURL") ?? ""
    var immichEndpoints: [NetworkShareEndpoint] = []
    if !immichURLOption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      for (idx, raw) in immichURLOption.split(separator: ",").enumerated() {
        let u = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !u.isEmpty else { continue }
        immichEndpoints.append(
          NetworkShareEndpoint(id: "cli-immich-\(idx + 1)", label: "Immich \(idx + 1)", shareURL: u)
        )
      }
    } else if selectedDestCfg?.kind == .immich, let cfgImmich = selectedDestCfg?.immichEndpoints {
      immichEndpoints = cfgImmich
    }

    let endpointOption = values.option("endpoint") ?? ""
    var endpoints: [NetworkShareEndpoint] = []
    if !endpointOption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      for (idx, raw) in endpointOption.split(separator: ",").enumerated() {
        let u = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !u.isEmpty else { continue }
        endpoints.append(
          NetworkShareEndpoint(id: "cli-ep-\(idx + 1)", label: "Endpoint \(idx + 1)", shareURL: u)
        )
      }
    } else if let cfgEndpoints = selectedDestCfg?.shareEndpoints, !cfgEndpoints.isEmpty {
      endpoints = cfgEndpoints
    }

    let isImmichMode =
      !immichEndpoints.isEmpty
      || (endpointOption.isEmpty && values.option("dest") == nil
        && selectedDestCfg?.kind == .immich)
    let destPath =
      values.option("dest")
      ?? (selectedDestCfg?.rootPath.isEmpty == false ? selectedDestCfg?.rootPath : nil)
    let subpath = values.option("subpath") ?? selectedDestCfg?.archiveSubpath ?? ""
    let hasDestinationTarget =
      isImmichMode || (destPath != nil && !(destPath ?? "").isEmpty) || !endpoints.isEmpty

    if let album = values.option("album"), !album.isEmpty {
      multiConfig.photos.pilotAlbumName = album
    }
    if let batchStr = values.option("batchSize"), let b = Int(batchStr), b > 0 {
      multiConfig.photos.batchSize = b
    }
    if values.flag("allowCloudDownload") {
      multiConfig.photos.allowNetworkDownloadForCloudOriginals = true
    }

    let requireNet = values.flag("requireNetworkMount") || !endpoints.isEmpty
    let sampleCount = values.option("sample").flatMap(Int.init) ?? 5
    let inventoryStore = try PhotosInventoryStore()
    let journal = try PublicationJournal()
    let staging = StagingManager(
      minFreeBytes: Int64(multiConfig.photos.stagingMinFreeGB * 1_073_741_824),
      maxUsageBytes: Int64(multiConfig.photos.stagingMaxUsageGB * 1_073_741_824)
    )

    let resolvedEndpoints = endpoints
    let resolvedImmichEndpoints = immichEndpoints
    let apiKeyEnvName = values.option("immichAPIKeyEnv") ?? "IMMICH_API_KEY"
    let immichEnvKey = ProcessInfo.processInfo.environment[apiKeyEnvName]

    let buildPrimaryDest: @Sendable () -> any ArchiveDestination = {
      if isImmichMode {
        let creds: any ImmichCredentialProviding =
          if let immichEnvKey, !immichEnvKey.isEmpty {
            StaticImmichCredentialProvider(immichEnvKey)
          } else {
            KeychainImmichCredentialProvider()
          }
        return ImmichDestination(
          id: selectedDestCfg?.id ?? "cli-immich",
          name: selectedDestCfg?.name ?? "Immich Server",
          endpoints: resolvedImmichEndpoints,
          features: ImmichSyncFeatureFlags(
            deviceID: selectedDestCfg?.immichDeviceID ?? "mac-relay",
            syncAlbums: selectedDestCfg?.immichSyncAlbums ?? true,
            syncStacks: selectedDestCfg?.immichSyncStacks ?? true,
            syncTags: selectedDestCfg?.immichSyncTags ?? true,
            syncPeopleAndFaces: selectedDestCfg?.immichSyncPeopleAndFaces ?? true
          ),
          keychainAccount: selectedDestCfg?.keychainAccount ?? "cli-immich",
          credentialProvider: creds
        )
      }
      let fallbackRoot = URL(
        fileURLWithPath: destPath
          ?? FileManager.default.temporaryDirectory.appendingPathComponent("mac-relay-unconfigured")
          .path, isDirectory: true)
      return AtomicFilesystemDestination(
        id: selectedDestCfg?.id ?? "cli-primary",
        name: selectedDestCfg?.name ?? fallbackRoot.path,
        rootURL: fallbackRoot,
        shareEndpoints: resolvedEndpoints,
        archiveSubpath: subpath,
        autoMountEnabled: selectedDestCfg?.autoMountEnabled ?? true,
        requireNetworkFilesystem: requireNet,
        mountManager: NetworkMountManager.shared
      )
    }

    switch subaction {
    case "verify":
      guard hasDestinationTarget else {
        throw ParsedValuesError.invalidOption(
          "--dest, --endpoint, or --immich-url is required for `photos verify`")
      }
      let primary = buildPrimaryDest()
      if let immich = primary as? ImmichDestination {
        let health = try await immich.checkHealth()
        StdoutWriter.writeLine("Immich Health: \(health.detail)")
        let items = await immich.allIndexedAssets()
        var passed = 0
        var failed = 0
        for item in items.prefix(sampleCount) {
          let r = try await immich.verifyRevision(
            relativeAssetDir: item.relativeAssetDir, revisionName: item.revisionName)
          if r.verified {
            passed += 1
          } else {
            failed += 1
            StdoutWriter.writeLine(
              "  FAIL \(item.relativeAssetDir): \(r.mismatchReason ?? "unknown")")
          }
        }
        StdoutWriter.writeLine("Verified \(passed)/\(passed + failed) Immich asset(s).")
        guard failed == 0 else {
          throw DestinationError.verificationFailed(
            "\(failed) Immich asset(s) failed verification.")
        }
        break
      }
      let verifyRoot: URL
      if !endpoints.isEmpty, let fsPrimary = primary as? AtomicFilesystemDestination {
        _ = try await fsPrimary.checkHealth()
        verifyRoot = fsPrimary.currentArchiveRootURL()
        if let summary = await fsPrimary.activeEndpointSummary() {
          StdoutWriter.writeLine("Active Endpoint: \(summary)")
        }
      } else {
        verifyRoot = URL(fileURLWithPath: destPath!, isDirectory: true)
      }
      let verifier = RestoreVerifier()
      let report = try await verifier.verifyFilesystemSample(
        from: verifyRoot,
        label: "ArchiveVerify",
        sampleCount: max(sampleCount, 100_000)
      )
      StdoutWriter.writeLine(
        "Verified \(report.passedCount)/\(report.sampledAssetCount) asset(s) at \(verifyRoot.path)"
      )
      for item in report.assets where !item.passed {
        StdoutWriter.writeLine(
          "  FAIL \(item.relativeAssetDir): \(item.failureReason ?? "unknown")")
      }
      guard report.allPassed else {
        throw DestinationError.verificationFailed(
          "\(report.failedCount) archived asset(s) failed verification at \(verifyRoot.path)"
        )
      }

    case "restore-verify":
      let snapshotPath = values.option("snapshot") ?? destPath
      let independentPath = values.option("independentCopy")
      guard snapshotPath != nil || independentPath != nil else {
        throw ParsedValuesError.invalidOption(
          "Provide --snapshot <path> and/or --independent-copy <path> for restore-verify")
      }
      let verifier = RestoreVerifier()
      var snapReport: RestoreVerificationReport?
      var copyReport: RestoreVerificationReport?
      if let snapshotPath, !snapshotPath.isEmpty {
        let r = try await verifier.verifyFilesystemSample(
          from: URL(fileURLWithPath: snapshotPath, isDirectory: true),
          label: "Snapshot",
          sampleCount: sampleCount
        )
        snapReport = r
        StdoutWriter.writeLine(
          "Snapshot (\(snapshotPath)): \(r.passedCount)/\(r.sampledAssetCount) passed"
        )
      }
      if let independentPath, !independentPath.isEmpty {
        let r = try await verifier.verifyFilesystemSample(
          from: URL(fileURLWithPath: independentPath, isDirectory: true),
          label: "IndependentCopy",
          sampleCount: sampleCount
        )
        copyReport = r
        StdoutWriter.writeLine(
          "Independent Copy (\(independentPath)): \(r.passedCount)/\(r.sampledAssetCount) passed"
        )
      }
      let dual = DualRestoreVerificationReport(
        snapshotReport: snapReport, independentCopyReport: copyReport)
      guard dual.allPassed else {
        throw DestinationError.verificationFailed(
          "One or more restore verification samples failed.")
      }

    case "pilot", "backfill", "reconcile", "status", "two-way-sync":
      let primaryDest = buildPrimaryDest()
      #if os(macOS)
        let enricher = LivePhotosSQLiteEnricher(
          databasePath: multiConfig.photos.resolvedPhotosDatabasePath)
        let library = LivePhotosLibraryProvider(metadataEnricher: enricher)
      #else
        let library = MockPhotosLibraryProvider()
      #endif
      let pipeline = PhotosRelayPipeline(
        library: library,
        inventoryStore: inventoryStore,
        journal: journal,
        stagingManager: staging,
        primaryDestination: primaryDest,
        config: multiConfig.photos,
        offNASMarkerRootURL: nil
      )

      if subaction == "status" {
        if hasDestinationTarget {
          _ = try? await primaryDest.checkHealth()
        }
        if let fsPrimary = primaryDest as? AtomicFilesystemDestination,
          let activeSummary = await fsPrimary.activeEndpointSummary()
        {
          StdoutWriter.writeLine("Active Endpoint:   \(activeSummary)")
        } else if let immichPrimary = primaryDest as? ImmichDestination,
          let activeSummary = await immichPrimary.activeEndpointSummary()
        {
          StdoutWriter.writeLine("Active Immich:     \(activeSummary)")
        }
        let auth = await library.authorizationStatus()
        let report = try await pipeline.generateReconciliationReport(writeReportFile: false)
        let iso = ISO8601DateFormatter()
        StdoutWriter.writeLine("Photos TCC:        \(auth.rawValue)")
        StdoutWriter.writeLine("Baseline Total:    \(report.counts.totalBaseline)")
        StdoutWriter.writeLine("Verified:          \(report.counts.verifiedCount)")
        StdoutWriter.writeLine(
          "Pending:           \(report.counts.pendingCount + report.counts.discoveredCount)")
        StdoutWriter.writeLine("Excluded:          \(report.counts.excludedCount)")
        StdoutWriter.writeLine("Conflicts:         \(report.counts.conflictCount)")
        StdoutWriter.writeLine("Retained Deleted:  \(report.counts.sourceDeletedRetainedCount)")
        StdoutWriter.writeLine(
          "Oldest Pending:    \(report.oldestPendingItem.map { "\($0.assetID) (\($0.reason?.rawValue ?? "pending"))" } ?? "none")"
        )
        StdoutWriter.writeLine(
          "Last Delivery:     \(report.lastVerifiedDeliveryAt.map { iso.string(from: $0) } ?? "never")"
        )
        StdoutWriter.writeLine(
          "Off-NAS Backup:    [\(report.lastOffNASBackup.state.rawValue)] \(report.lastOffNASBackup.detail)"
        )
        return
      }

      if subaction == "two-way-sync" {
        guard let immichDest = primaryDest as? ImmichDestination else {
          throw ParsedValuesError.invalidOption(
            "`photos two-way-sync` requires an Immich primary destination (--dest-id or --immich-url)"
          )
        }
        let opts =
          selectedDestCfg.map(ImmichTwoWaySyncOptions.init(from:))
          ?? ImmichTwoWaySyncOptions(
            importNewAssets: true, syncFavorites: true, syncAlbums: true,
            syncDatesAndLocations: true)
        #if os(macOS)
          let engine = ImmichTwoWaySyncEngine(
            destination: immichDest,
            library: library,
            writer: LivePhotosLibraryWriter(),
            inventoryStore: inventoryStore,
            stagingManager: staging,
            options: opts
          )
          let rep = try await engine.runSync()
          StdoutWriter.writeLine(
            "Immich 2-way sync: imported=\(rep.importedAssets), favorites=\(rep.favoritesSyncedToApple), dates/GPS=\(rep.datesOrLocationsSyncedToApple), albums=\(rep.albumsSyncedToApple), skipped=\(rep.skippedAlreadyIndexed), errors=\(rep.errors.count)"
          )
        #endif
        return
      }

      guard hasDestinationTarget else {
        throw ParsedValuesError.invalidOption(
          "--dest, --endpoint, or --immich-url is required for `photos \(subaction)`")
      }

      if let fsPrimary = primaryDest as? AtomicFilesystemDestination,
        let activeSummary = await fsPrimary.activeEndpointSummary()
      {
        StdoutWriter.writeLine("Active Endpoint: \(activeSummary)")
      } else if let immichPrimary = primaryDest as? ImmichDestination {
        let h = try await immichPrimary.checkHealth()
        StdoutWriter.writeLine("Active Immich: \(h.detail)")
      }

      if subaction == "pilot" {
        let albumName = multiConfig.photos.pilotAlbumName
        guard !albumName.isEmpty else {
          throw ParsedValuesError.invalidOption("--album <name> is required for `photos pilot`")
        }
        let report = try await pipeline.runPilot(albumName: albumName)
        if let fsPrimary = primaryDest as? AtomicFilesystemDestination,
          let activeSummary = await fsPrimary.activeEndpointSummary()
        {
          StdoutWriter.writeLine("Published via: \(activeSummary)")
        } else if let immichPrimary = primaryDest as? ImmichDestination,
          let activeSummary = await immichPrimary.activeEndpointSummary()
        {
          StdoutWriter.writeLine("Published via Immich: \(activeSummary)")
        }
        StdoutWriter.writeLine(
          "Pilot '\(albumName)': scanned=\(report.scannedAssets), created=\(report.revisionsCreated), skipped=\(report.skippedIdentical), pending=\(report.pendingAssets), conflicts=\(report.conflictAssets)"
        )
      } else if subaction == "backfill" {
        let baseline = try await pipeline.captureBaselineInventory(
          albumName: multiConfig.photos.pilotAlbumName.isEmpty
            ? nil : multiConfig.photos.pilotAlbumName)
        StdoutWriter.writeLine("Captured baseline inventory: \(baseline) asset(s)")
        let report = try await pipeline.runBoundedBackfill(
          batchSize: multiConfig.photos.batchSize, start: .userInitiated)
        if let activeSummary = await describeActiveEndpoint(primaryDest) {
          StdoutWriter.writeLine("Published via: \(activeSummary)")
        }
        StdoutWriter.writeLine(
          "Bounded Backfill: created=\(report.revisionsCreated), skipped=\(report.skippedIdentical), pending=\(report.pendingAssets), conflicts=\(report.conflictAssets)"
        )
      } else if subaction == "reconcile" {
        _ = try await pipeline.captureBaselineInventory()
        let report = try await pipeline.generateReconciliationReport(writeReportFile: true)
        if let activeSummary = await describeActiveEndpoint(primaryDest) {
          StdoutWriter.writeLine("Active Endpoint: \(activeSummary)")
        }
        StdoutWriter.writeLine(
          "Reconciliation: baseline=\(report.counts.totalBaseline), verified=\(report.counts.verifiedCount), pending=\(report.counts.pendingCount + report.counts.discoveredCount), excluded=\(report.counts.excludedCount), conflicts=\(report.counts.conflictCount), retainedDeleted=\(report.counts.sourceDeletedRetainedCount)"
        )
        if let rp = report.reportFilePath {
          StdoutWriter.writeLine("Report JSON: \(rp)")
        }
      }

    default:
      throw ParsedValuesError.invalidOption(
        "photos subaction '\(subaction)' (expected: pilot, verify, status, backfill, reconcile, restore-verify, two-way-sync)"
      )
    }
  }

  private static func describeActiveEndpoint(_ dest: any ArchiveDestination) async -> String? {
    if let fs = dest as? AtomicFilesystemDestination {
      return await fs.activeEndpointSummary()
    }
    if let im = dest as? ImmichDestination {
      return await im.activeEndpointSummary()
    }
    return nil
  }

  private static func runSourcesSubcommand(values: ParsedValues, runtime: RuntimeOptions)
    async throws
  {
    let subaction = (values.argument(1) ?? "status").lowercased()
    let multiConfig = try MultiRelayConfigStore().load()
    let destPath = values.option("dest") ?? multiConfig.destinations.first?.rootPath
    let inv = try SourcesInventoryStore()

    if subaction == "status" {
      for kind in [PipelineKind.voiceMemos, .appleNotes, .contactsSnapshot] {
        let items = try inv.items(sourceKind: kind)
        let verified = items.filter { $0.status == .verified }.count
        let retained = items.filter { $0.status == .sourceDeletedRetained }.count
        StdoutWriter.writeLine(
          "\(kind.displayName): verified=\(verified), retainedDeleted=\(retained)")
      }
      return
    }

    guard subaction == "run" else {
      throw ParsedValuesError.invalidOption(
        "sources subaction '\(subaction)' (expected: run, status)")
    }
    guard let destPath, !destPath.isEmpty else {
      throw ParsedValuesError.invalidOption("--dest is required for `sources run`")
    }

    let dest = AtomicFilesystemDestination(
      id: "cli-sources",
      name: destPath,
      rootURL: URL(fileURLWithPath: destPath, isDirectory: true),
      requireNetworkFilesystem: values.flag("requireNetworkMount")
    )
    let staging = StagingManager()

    let vmSource = VoiceMemosSource(
      recordingsDirectory: URL(
        fileURLWithPath: multiConfig.additionalSources.voiceMemosSourcePath, isDirectory: true),
      inventoryStore: inv,
      stagingManager: staging,
      destination: dest
    )
    let vmRes = try await vmSource.syncOnce()
    StdoutWriter.writeLine(
      "Voice Memos: scanned=\(vmRes.scanned), created=\(vmRes.revisionsCreated), skipped=\(vmRes.skippedIdentical)"
    )

    let notesSource = AppleNotesSource(
      noteStoreDatabasePath: multiConfig.additionalSources.notesDatabasePath,
      inventoryStore: inv,
      stagingManager: staging,
      destination: dest
    )
    let notesRes = try await notesSource.syncOnce()
    StdoutWriter.writeLine(
      "Apple Notes: scanned=\(notesRes.scanned), created=\(notesRes.revisionsCreated), skipped=\(notesRes.skippedIdentical)"
    )

    #if os(macOS)
      let contactsProvider = LiveAppleContactsSnapshotProvider()
    #else
      let contactsProvider = InMemoryContactsSnapshotProvider(records: [])
    #endif
    let contactsSource = ContactsSnapshotSource(
      provider: contactsProvider,
      inventoryStore: inv,
      stagingManager: staging,
      destination: dest
    )
    let csRes = try await contactsSource.snapshotNow()
    StdoutWriter.writeLine(
      "Contacts Snapshot: contacts=\(csRes.contactCount), newRevision=\(csRes.createdNewRevision), rev=\(csRes.revisionName)"
    )
  }

  private static func runDiscoverSubcommand(values: ParsedValues, runtime: RuntimeOptions)
    async throws
  {
    let allowSelfSigned = values.flag("allowSelfSignedTLS")

    if let probeTarget = values.option("probe"),
      !probeTarget.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      let res = await ImmichEndpointProbe.probe(
        probeTarget,
        allowSelfSignedTLS: allowSelfSigned,
        timeoutSeconds: 2.5
      )
      if runtime.jsonOutput {
        struct ProbeJSON: Encodable {
          let status: String
          let input: String
          let resolvedURL: String?
          let immichVersion: String?
          let detail: String
          let triedURLs: [String]
        }
        try JSONLines.print(
          ProbeJSON(
            status: res.status.rawValue,
            input: res.input,
            resolvedURL: res.resolvedURL,
            immichVersion: res.immichVersion,
            detail: res.detail,
            triedURLs: res.triedURLs
          )
        )
      } else {
        StdoutWriter.writeLine("Status: \(res.status.rawValue)")
        if let resolved = res.resolvedURL {
          StdoutWriter.writeLine("Resolved URL: \(resolved)")
        }
        if let ver = res.immichVersion {
          StdoutWriter.writeLine("Immich Version: \(ver)")
        }
        StdoutWriter.writeLine("Detail: \(res.detail)")
        StdoutWriter.writeLine("Tried: \(res.triedURLs.joined(separator: ", "))")
      }
      if res.status == .unreachable {
        throw ParsedValuesError.invalidOption("Unreachable Immich endpoint: \(probeTarget)")
      }
      return
    }

    let svcArg = (values.option("service") ?? "all").lowercased()
    let serviceTypes: Set<DiscoveredServiceType>
    switch svcArg {
    case "all", "":
      serviceTypes = Set(DiscoveredServiceType.allCases)
    case "immich":
      serviceTypes = [.immich]
    case "smb":
      serviceTypes = [.smbShare]
    case "nfs":
      serviceTypes = [.nfsShare]
    case "s3", "minio":
      serviceTypes = [.s3Compatible]
    default:
      throw ParsedValuesError.invalidOption(
        "service '\(svcArg)' (expected: all | immich | smb | nfs | s3)")
    }

    let engine = ServiceDiscoveryEngine(
      providers: ServiceDiscoveryEngine.defaultProviders(allowSelfSignedTLS: allowSelfSigned),
      transportFactory: { _ in
        URLSessionHTTPTransport(allowSelfSignedTLS: allowSelfSigned)
      }
    )
    let result = await engine.scan(
      options: DiscoveryScanOptions(
        serviceTypes: serviceTypes,
        includeExtendedPorts: values.flag("extendedPorts")
      )
    )

    if runtime.jsonOutput {
      try JSONLines.print(result)
      return
    }

    StdoutWriter.writeLine(
      String(
        format:
          "Discovery finished in %.2fs (LAN hosts=%d, Tailscale peers=%d, Bonjour=%d)",
        result.durationSeconds,
        result.scannedLANHosts,
        result.scannedTailscalePeers,
        result.bonjourCandidates
      )
    )
    if result.services.isEmpty {
      StdoutWriter.writeLine("No matching services found.")
    } else {
      for svc in result.services {
        let verPart = svc.version.map { " \($0)" } ?? ""
        StdoutWriter.writeLine(
          "  [\(svc.serviceType.shortTag)\(verPart)] \(svc.canonicalURL) (\(svc.origin.badgeText) · \(svc.suggestedLabel))"
        )
      }
    }
    for note in result.notes {
      StdoutWriter.writeLine("  Note: \(note)")
    }
  }

  private static func parseSinceDate(sinceOption: String?, daysOption: String?) throws -> Date {
    if let daysStr = daysOption, let days = Int(daysStr), days > 0 {
      return Date().addingTimeInterval(-TimeInterval(days) * 86_400)
    }
    if let sinceStr = sinceOption, !sinceStr.isEmpty {
      if let iso = ISO8601DateFormatter().date(from: sinceStr) {
        return iso
      }
      let df = DateFormatter()
      df.locale = Locale(identifier: "en_US_POSIX")
      df.dateFormat = "yyyy-MM-dd"
      if let date = df.date(from: sinceStr) {
        return date
      }
      throw ParsedValuesError.invalidOption("since '\(sinceStr)' (use YYYY-MM-DD or ISO8601)")
    }
    // Default to last 7 days
    return Date().addingTimeInterval(-7 * 86_400)
  }
}
