import Commander
import Foundation
import IMsgCore
import IMsgRPC
import IMsgRelayCore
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
        Saved archive runs follow active routes. Use --dest-id to narrow the run to one connection.
        Without storage settings, give an explicit destination for a one-time run.
        discover             Probe an endpoint (--probe HOST) or scan LAN/Tailscale/Bonjour services
      """,
    signature: CommandSignatures.withRuntimeFlags(
      CommandSignature(
        arguments: [
          .make(
            label: "action",
            help:
              """
              action: auth | run | backfill | contacts-sync | smoke-test | status | install-agent | uninstall-agent | \
              photos | sources | discover
              """,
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
}

extension RelayCommand {
  static func run(values: ParsedValues, runtime: RuntimeOptions) async throws {
    let action = (values.positional.first ?? "").lowercased()
    switch action {
    case "photos":
      return try await runPhotosSubcommand(values: values, runtime: runtime)

    case "sources":
      return try await runSourcesSubcommand(values: values, runtime: runtime)

    case "discover":
      return try await runDiscoverSubcommand(values: values, runtime: runtime)

    default: break
    }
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
    var contactsAllowed = false
    if ["run", "backfill", "contacts-sync", "smoke-test"].contains(action) {
      let policy = try MultiRelayConfigStore().load()
      contactsAllowed = policy.routePolicy.permits(from: .contacts, to: .google("primary"))
      config = config.limitedByRoutes(policy, accountID: "primary")
      let messagesAllowed = config.relayIMessages || config.relaySMS
      guard policy.messagesGmailEnabled,
        action != "backfill" || messagesAllowed,
        action != "contacts-sync" || config.enableContactEnrichmentSync,
        action != "smoke-test" || (contactsAllowed && messagesAllowed),
        messagesAllowed || config.enableContactEnrichmentSync
      else {
        throw ParsedValuesError.invalidOption(
          "This flow is off or blocked. Check Connections and Flows in Mac Relay.")
      }
    }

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
        contactsDirectory: contactsAllowed
          ? AppleContactsDirectory() : InMemoryContactsDirectory(cards: []),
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
        contactsDirectory: contactsAllowed
          ? AppleContactsDirectory() : InMemoryContactsDirectory(cards: []),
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
        contactsDirectory: contactsAllowed
          ? AppleContactsDirectory() : InMemoryContactsDirectory(cards: []),
        config: config
      )
      let report = try await service.runContactSync(dryRun: dryRunFlag || config.dryRun)
      StdoutWriter.writeLine(
        """
        Contacts Sync\(report.dryRun ? " (DRY-RUN)" : ""): \(report.appendedCount) appended, \
        \(report.createdCount) created, \(report.skippedCount) skipped
        """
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

    default:
      throw ParsedValuesError.invalidOption(
        """
        action '\(action)' \
        (expected: auth, run, backfill, contacts-sync, smoke-test, status, install-agent, uninstall-agent, \
        photos, sources, discover)
        """
      )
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
