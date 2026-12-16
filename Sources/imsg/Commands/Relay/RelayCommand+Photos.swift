import Commander
import Foundation
import IMsgCore
import IMsgRPC
import PhotosRelayCore
import RelayCore

extension RelayCommand {
  static func runPhotosSubcommand(values: ParsedValues, runtime: RuntimeOptions)
    async throws
  {
    let subaction = (values.argument(1) ?? "status").lowercased()
    let multiStore = MultiRelayConfigStore()
    var multiConfig = try multiStore.load()

    let selectedDestCfg = try photoStorage(values: values, config: multiConfig, action: subaction)
    let routes = multiConfig.routePolicy
    let mayImport = selectedDestCfg.map { multiConfig.activeImport(from: $0.id) != nil } ?? false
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
    } else if selectedDestCfg?.kind == .smbNAS, let cfgEndpoints = selectedDestCfg?.shareEndpoints,
      !cfgEndpoints.isEmpty
    {
      endpoints = cfgEndpoints
    }

    let isImmichMode =
      !immichEndpoints.isEmpty
      || (endpointOption.isEmpty && values.option("dest") == nil
        && selectedDestCfg?.kind == .immich)
    let destPath =
      selectedDestCfg.map { $0.rootPath } ?? values.option("dest")
    let subpath = values.option("subpath") ?? selectedDestCfg?.archiveSubpath ?? ""
    let hasDestinationTarget =
      selectedDestCfg != nil || isImmichMode || destPath?.isEmpty == false || !endpoints.isEmpty
    if (isImmichMode || values.option("immichURL") != nil) && immichEndpoints.isEmpty {
      throw ParsedValuesError.invalidOption("immich-url (missing Immich endpoint)")
    }
    if values.option("endpoint") != nil && endpoints.isEmpty {
      throw ParsedValuesError.invalidOption("endpoint (missing share endpoint)")
    }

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
    let immichEnvKey =
      selectedDestCfg == nil && isImmichMode
      ? ProcessInfo.processInfo.environment[apiKeyEnvName] : nil

    let buildPrimaryDest: @Sendable () throws -> any ArchiveDestination = {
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
          credentialProvider: creds,
          transport: URLSessionHTTPTransport(
            allowSelfSignedTLS: selectedDestCfg?.immichAllowSelfSignedTLS ?? false),
          preferredLibrary: routes.preferredLibrary(for: selectedDestCfg?.id ?? "cli-immich"),
          syncFavorites: mayImport && selectedDestCfg?.immichTwoWayFavorites == true,
          syncDatesAndLocations: mayImport && selectedDestCfg?.immichTwoWayDatesAndLocations == true
        )
      }
      if let selectedDestCfg {
        return try savedArchive(selectedDestCfg, requireNetwork: requireNet)
      }
      let fallbackRoot = URL(
        fileURLWithPath: destPath
          ?? FileManager.default.temporaryDirectory.appendingPathComponent("mac-relay-unconfigured")
          .path, isDirectory: true)
      return AtomicFilesystemDestination(
        id: "cli-primary",
        name: fallbackRoot.path,
        rootURL: fallbackRoot,
        shareEndpoints: resolvedEndpoints,
        archiveSubpath: subpath,
        autoMountEnabled: true,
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
      try await verifyArchive(try buildPrimaryDest(), sampleCount: sampleCount)

    case "restore-verify":
      try await verifyRestore(values: values, destPath: destPath, sampleCount: sampleCount)

    case "pilot", "backfill", "reconcile", "status", "two-way-sync":
      let primaryDest = try buildPrimaryDest()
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
          selectedDestCfg.map {
            ImmichTwoWaySyncOptions(from: $0, preferredLibrary: routes.preferredLibrary(for: $0.id))
          }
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
            """
            Immich 2-way sync: imported=\(rep.importedAssets), favorites=\(rep.favoritesSyncedToApple), \
            dates/GPS=\(rep.datesOrLocationsSyncedToApple), albums=\(rep.albumsSyncedToApple), \
            skipped=\(rep.skippedAlreadyIndexed), errors=\(rep.errors.count)
            """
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
          """
          Pilot '\(albumName)': scanned=\(report.scannedAssets), created=\(report.revisionsCreated), \
          skipped=\(report.skippedIdentical), pending=\(report.pendingAssets), conflicts=\(report.conflictAssets)
          """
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
          """
          Bounded Backfill: created=\(report.revisionsCreated), skipped=\(report.skippedIdentical), \
          pending=\(report.pendingAssets), conflicts=\(report.conflictAssets)
          """
        )
      } else if subaction == "reconcile" {
        _ = try await pipeline.captureBaselineInventory()
        let report = try await pipeline.generateReconciliationReport(writeReportFile: true)
        if let activeSummary = await describeActiveEndpoint(primaryDest) {
          StdoutWriter.writeLine("Active Endpoint: \(activeSummary)")
        }
        StdoutWriter.writeLine(
          """
          Reconciliation: baseline=\(report.counts.totalBaseline), verified=\(report.counts.verifiedCount), \
          pending=\(report.counts.pendingCount + report.counts.discoveredCount), \
          excluded=\(report.counts.excludedCount), conflicts=\(report.counts.conflictCount), \
          retainedDeleted=\(report.counts.sourceDeletedRetainedCount)
          """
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
}

extension RelayCommand {
  fileprivate static func verifyArchive(_ primary: any ArchiveDestination, sampleCount: Int)
    async throws
  {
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
      return
    }
    let verifyRoot: URL
    if let fsPrimary = primary as? AtomicFilesystemDestination {
      if !fsPrimary.shareEndpoints.isEmpty || fsPrimary.requireNetworkFilesystem
        || fsPrimary.expectedVolumeUUID != nil
      {
        _ = try await fsPrimary.checkHealth()
      }
      verifyRoot = fsPrimary.currentArchiveRootURL()
      if let summary = await fsPrimary.activeEndpointSummary() {
        StdoutWriter.writeLine("Active Endpoint: \(summary)")
      }
    } else if let local = primary as? LocalVolumeDestination {
      _ = try await local.checkHealth()
      verifyRoot = local.rootURL
    } else {
      throw ParsedValuesError.invalidOption(
        "dest-id (verification requires a filesystem or Immich)")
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
  }

  fileprivate static func verifyRestore(values: ParsedValues, destPath: String?, sampleCount: Int)
    async throws
  {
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
  }
}
