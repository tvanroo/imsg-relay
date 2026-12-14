import Foundation
import IMsgCore
import SQLite
import Testing

@testable import IMsgRelayCore
@testable import PhotosRelayCore
@testable import RelayCore

private actor DrillMockGmailClient: GmailAPIClient {
  func ensureLabels(names: [String], clientID: String) async throws -> [String: String] {
    Dictionary(uniqueKeysWithValues: names.map { ($0, "lbl_\($0)") })
  }

  func importMessage(rawMime: Data, labelIDs: [String], threadID: String?, clientID: String)
    async throws -> GmailImportResult
  {
    GmailImportResult(messageID: "m-\(UUID().uuidString.prefix(6))", threadID: threadID ?? "t-1")
  }
}

private actor DrillMockPeopleClient: PeopleAPIClient {
  func listConnections(clientID: String) async throws -> [GooglePersonRecord] { [] }
  func ensureContactGroup(name: String, clientID: String) async throws -> String {
    "contactGroups/1"
  }
  func appendContactValues(
    person: GooglePersonRecord,
    newPhones: [String],
    newEmails: [String],
    clientID: String
  ) async throws -> GooglePersonRecord {
    person
  }
  func removeSyntheticAliases(
    person: GooglePersonRecord,
    aliasesToRemove: [String],
    clientID: String
  ) async throws -> GooglePersonRecord {
    person
  }
  func createContact(
    givenName: String?,
    familyName: String?,
    fullName: String,
    phones: [String],
    emails: [String],
    groupResourceName: String?,
    clientID: String
  ) async throws -> GooglePersonRecord {
    GooglePersonRecord(
      resourceName: "people/1", etag: "1", displayName: fullName, emails: emails, phones: phones)
  }
}

@Suite("Pass 2 Failure Drill Tests")
struct Pass2FailureDrillTests {
  private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("mac-relay-pass2-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func sampleAsset(
    id: String = "AAAAAAAA-1111-2222-3333-444444444444/L0/001",
    resources: [PhotosResourceDescriptor]? = nil
  ) -> (PhotosAssetDescriptor, [String: Data]) {
    let res =
      resources ?? [
        PhotosResourceDescriptor(
          resourceID: "r1", kind: .originalPhoto, archivedFilename: "original.heic",
          originalFilename: "IMG_1001.HEIC", uti: "public.heic")
      ]
    let desc = PhotosAssetDescriptor(
      localIdentifier: id,
      creationDate: Date(timeIntervalSince1970: 1_710_000_000),
      mediaType: "image",
      albumNames: ["Drill"],
      resources: res
    )
    var payloads: [String: Data] = [:]
    for r in res {
      payloads[r.archivedFilename] = Data("DATA-\(r.archivedFilename)".utf8)
    }
    return (desc, payloads)
  }

  @Test("Drill 1: SMB disconnect mid-copy retries cleanly & unmounted local stub is refused")
  func smbDisconnectAndStubProtection() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let archiveRoot = temp.appendingPathComponent("SMBShare")
    let stagingRoot = temp.appendingPathComponent("Staging")
    let fi = FaultInjector(failSMBMidCopyCount: 1)

    let lib = MockPhotosLibraryProvider(faultInjector: fi)
    let (asset, payloads) = sampleAsset()
    lib.upsertAsset(asset, componentPayloads: payloads)

    let store = try PhotosInventoryStore(path: ":memory:")
    let journal = try PublicationJournal(path: ":memory:")
    let staging = StagingManager(
      rootURL: stagingRoot,
      minFreeBytes: 1_000_000,
      maxUsageBytes: 100_000_000,
      freeBytesProvider: { _ in 50_000_000_000 }
    )

    let dest = AtomicFilesystemDestination(
      id: "smb-nas",
      name: "NAS SMB",
      rootURL: archiveRoot,
      requireNetworkFilesystem: false,
      faultInjector: fi
    )

    let pipeline = PhotosRelayPipeline(
      library: lib,
      inventoryStore: store,
      journal: journal,
      stagingManager: staging,
      primaryDestination: dest,
      config: PhotosPipelineConfig(enabled: true),
      faultInjector: fi,
      retryDelaySeconds: 0.01
    )

    // 1 mid-copy drop automatically recovers cleanly on retry without orphaned rev
    let report = try await pipeline.runPilot()
    #expect(report.revisionsCreated == 1)
    let rec = try #require(try store.asset(id: asset.localIdentifier))
    #expect(rec.status == .verified)

    // Unmounted /Volumes stub check when requireNetworkFilesystem = true
    let strictStub = AtomicFilesystemDestination(
      id: "smb-strict",
      name: "Strict SMB",
      rootURL: archiveRoot,
      requireNetworkFilesystem: true,
      filesystemTypeProvider: { _ in "apfs" }
    )
    await #expect(throws: DestinationError.self) {
      _ = try await strictStub.checkHealth()
    }
  }

  @Test(
    "Drill 2 & 3: Pre-publish and Post-publish crash recovery yield single verified revision without duplicates"
  )
  func preAndPostPublishCrashRecovery() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let archiveRoot = temp.appendingPathComponent("Archive")
    let stagingRoot = temp.appendingPathComponent("Staging")
    let dbURL = temp.appendingPathComponent("photos.sqlite")
    let journalURL = temp.appendingPathComponent("journal.sqlite")

    let fi = FaultInjector(crashBeforePublish: true)
    let lib = MockPhotosLibraryProvider(faultInjector: fi)
    let (a1, p1) = sampleAsset(id: "BBBBBBBB-1111-2222-3333-444444444444/L0/001")
    lib.upsertAsset(a1, componentPayloads: p1)

    let staging = StagingManager(
      rootURL: stagingRoot,
      minFreeBytes: 1_000_000,
      maxUsageBytes: 100_000_000,
      freeBytesProvider: { _ in 50_000_000_000 }
    )

    // Run 1: Crash just BEFORE atomic rename
    do {
      let store1 = try PhotosInventoryStore(path: dbURL.path)
      let journal1 = try PublicationJournal(path: journalURL.path)
      let dest1 = AtomicFilesystemDestination(
        id: "nas", name: "NAS", rootURL: archiveRoot, faultInjector: fi)
      let pipe1 = PhotosRelayPipeline(
        library: lib, inventoryStore: store1, journal: journal1,
        stagingManager: staging, primaryDestination: dest1,
        config: PhotosPipelineConfig(enabled: true), faultInjector: fi
      )
      await #expect(throws: SimulatedFaultError.self) {
        _ = try await pipe1.runPilot()
      }
      // Confirm no latest.json yet
      #expect(
        try await dest1.readLatestPointer(relativeAssetDir: a1.relativeArchiveDirectory) == nil)
    }

    // Restart after pre-publish crash -> now enable Post-publish crash before DB commit!
    await fi.setCrashAfterPublishBeforeCommit(true)
    do {
      let store2 = try PhotosInventoryStore(path: dbURL.path)
      let journal2 = try PublicationJournal(path: journalURL.path)
      let dest2 = AtomicFilesystemDestination(
        id: "nas", name: "NAS", rootURL: archiveRoot, faultInjector: fi)
      let pipe2 = PhotosRelayPipeline(
        library: lib, inventoryStore: store2, journal: journal2,
        stagingManager: staging, primaryDestination: dest2,
        config: PhotosPipelineConfig(enabled: true), faultInjector: fi
      )
      await #expect(throws: SimulatedFaultError.self) {
        _ = try await pipe2.runPilot()
      }
      // Orphaned .tmp cleaned; latest.json IS published on destination, though DB still hasn't committed!
      let latest = try await dest2.readLatestPointer(relativeAssetDir: a1.relativeArchiveDirectory)
      #expect(latest != nil)
      let preRestartRec = try store2.asset(id: a1.localIdentifier)
      #expect(preRestartRec?.status != .verified)
    }

    // Restart after post-publish crash -> recovery adopts destination revision as verified & next run creates 0 dupes!
    do {
      let store3 = try PhotosInventoryStore(path: dbURL.path)
      let journal3 = try PublicationJournal(path: journalURL.path)
      let dest3 = AtomicFilesystemDestination(
        id: "nas", name: "NAS", rootURL: archiveRoot, faultInjector: fi)
      let pipe3 = PhotosRelayPipeline(
        library: lib, inventoryStore: store3, journal: journal3,
        stagingManager: staging, primaryDestination: dest3,
        config: PhotosPipelineConfig(enabled: true), faultInjector: fi
      )
      let recoveryRun = try await pipe3.runPilot()
      #expect(recoveryRun.revisionsCreated == 0)
      #expect(recoveryRun.skippedIdentical == 1)
      let rec3 = try #require(try store3.asset(id: a1.localIdentifier))
      #expect(rec3.status == .verified)
      #expect(rec3.currentRevisionNumber == 1)
    }
  }

  @Test("Drill 4: Staging disk full pauses cleanly, cleans up, and resumes once space returns")
  func stagingDiskFullPausesAndResumes() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let fi = FaultInjector(simulateDiskFull: true)
    let lib = MockPhotosLibraryProvider(faultInjector: fi)
    let (a1, p1) = sampleAsset()
    lib.upsertAsset(a1, componentPayloads: p1)

    let store = try PhotosInventoryStore(path: ":memory:")
    let journal = try PublicationJournal(path: ":memory:")
    let staging = StagingManager(
      rootURL: temp.appendingPathComponent("Staging"),
      minFreeBytes: 1_000_000,
      maxUsageBytes: 100_000_000,
      faultInjector: fi,
      freeBytesProvider: { _ in 50_000_000_000 }
    )
    let dest = AtomicFilesystemDestination(
      id: "nas", name: "NAS", rootURL: temp.appendingPathComponent("Archive"))

    let pipeline = PhotosRelayPipeline(
      library: lib, inventoryStore: store, journal: journal,
      stagingManager: staging, primaryDestination: dest,
      config: PhotosPipelineConfig(enabled: true), faultInjector: fi
    )

    await #expect(throws: StagingError.self) {
      _ = try await pipeline.runPilot()
    }
    let snapPaused = await pipeline.healthSnapshot()
    #expect(snapPaused.state == .pausedDiskFull)
    #expect(staging.currentStagingUsageBytes() == 0)

    // Space restored -> resumes & verifies
    await fi.setSimulateDiskFull(false)
    let resumed = try await pipeline.runPilot()
    #expect(resumed.revisionsCreated == 1)
    let snapRunning = await pipeline.healthSnapshot()
    #expect(snapRunning.state == .running)
  }

  @Test("Drill 5: Photos TCC denied does not interrupt Messages -> Gmail pipeline")
  func photosDeniedKeepsMessagesAlive() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    // Create minimal Messages chat.db SQLite fixture
    let chatDB = temp.appendingPathComponent("chat.db")
    let rawDB = try Connection(chatDB.path)
    try rawDB.execute(
      """
      CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT, service TEXT);
      CREATE TABLE chat (ROWID INTEGER PRIMARY KEY, chat_identifier TEXT, guid TEXT, display_name TEXT, service_name TEXT);
      CREATE TABLE message (ROWID INTEGER PRIMARY KEY, handle_id INTEGER, text TEXT, guid TEXT, associated_message_guid TEXT, associated_message_type INTEGER DEFAULT 0, date INTEGER, is_from_me INTEGER, service TEXT);
      CREATE TABLE chat_handle_join (chat_id INTEGER, handle_id INTEGER);
      CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER, message_date INTEGER DEFAULT 0);
      CREATE TABLE attachment (ROWID INTEGER PRIMARY KEY, guid TEXT, filename TEXT, mime_type TEXT, transfer_name TEXT, total_bytes INTEGER, is_outgoing INTEGER);
      CREATE TABLE message_attachment_join (message_id INTEGER, attachment_id INTEGER);
      """)

    let msgStore = try MessageStore(path: chatDB.path)
    let relayStore = try RelayStore(path: ":memory:")
    let contactsDir = InMemoryContactsDirectory(cards: [])
    let relayConfig = RelayConfig(
      userEmail: "user@example.com",
      oauthClientID: "test-client",
      enableContactEnrichmentSync: false
    )
    let relayService = RelayService(
      messageStore: msgStore,
      relayStore: relayStore,
      gmailClient: DrillMockGmailClient(),
      peopleClient: DrillMockPeopleClient(),
      contactsDirectory: contactsDir,
      config: relayConfig
    )
    let messagesPipeline = MessagesGmailPipeline(
      relayService: relayService,
      statsProvider: { try? relayStore.statsSnapshot() },
      serviceFactory: { relayService }
    )

    let fi = FaultInjector(simulatePhotosAccessDenied: true)
    let lib = MockPhotosLibraryProvider(authState: .denied, faultInjector: fi)
    let photosPipeline = PhotosRelayPipeline(
      library: lib,
      inventoryStore: try PhotosInventoryStore(path: ":memory:"),
      journal: try PublicationJournal(path: ":memory:"),
      stagingManager: StagingManager(rootURL: temp.appendingPathComponent("Staging")),
      primaryDestination: AtomicFilesystemDestination(
        id: "nas", name: "NAS", rootURL: temp.appendingPathComponent("Archive")),
      config: PhotosPipelineConfig(enabled: true),
      faultInjector: fi
    )

    let supervisor = PipelineSupervisor()
    await supervisor.register(messagesPipeline)
    await supervisor.register(photosPipeline)
    await supervisor.startAll()
    try? await Task.sleep(nanoseconds: 100_000_000)

    let snaps = await supervisor.healthSnapshots()
    let photosSnap = snaps.first { $0.kind == .photosArchive }
    let msgSnap = snaps.first { $0.kind == .messagesGmail }

    #expect(photosSnap?.state == .permissionDenied)
    #expect(msgSnap?.state == .running)

    // Verify Messages -> Gmail still processes a newly inserted message while Photos is denied!
    try rawDB.run("INSERT INTO handle(ROWID, id, service) VALUES (1, '+15550100999', 'iMessage')")
    try rawDB.run(
      "INSERT INTO chat(ROWID, chat_identifier, guid, display_name, service_name) VALUES (1, '+15550100999', 'iMessage;-;+15550100999', 'Alex', 'iMessage')"
    )
    try rawDB.run("INSERT INTO chat_handle_join(chat_id, handle_id) VALUES (1, 1)")
    try rawDB.run(
      "INSERT INTO message(ROWID, handle_id, text, guid, date, is_from_me, service) VALUES (1, 1, 'Hello during Photos denial', 'msg-live-1', ?, 0, 'iMessage')",
      Int64((Date().timeIntervalSince1970 - MessageStore.appleEpochOffset) * 1_000_000_000)
    )
    try rawDB.run("INSERT INTO chat_message_join(chat_id, message_id) VALUES (1, 1)")

    let backfillSummary = try await relayService.runBackfill(since: Date(timeIntervalSince1970: 0))
    #expect(backfillSummary.relayedEmails >= 1)

    await supervisor.stopAll()
  }

  @Test(
    "Drill 6: Cloud-only missing originals are marked pending (never verified) with missing components list"
  )
  func cloudOnlyMissingOriginalNeverReportedBackedUp() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let lib = MockPhotosLibraryProvider()
    let (liveAsset, payloads) = sampleAsset(
      id: "CCCCCCCC-1111-2222-3333-444444444444/L0/001",
      resources: [
        PhotosResourceDescriptor(
          resourceID: "r1", kind: .originalPhoto, archivedFilename: "original.heic",
          originalFilename: "IMG_CLOUD.HEIC", uti: "public.heic", isLocallyAvailable: false),
        PhotosResourceDescriptor(
          resourceID: "r2", kind: .pairedLiveVideo, archivedFilename: "original_live.mov",
          originalFilename: "IMG_CLOUD.MOV", uti: "com.apple.quicktime-movie",
          isLocallyAvailable: false),
      ]
    )
    lib.upsertAsset(liveAsset, componentPayloads: payloads)

    let store = try PhotosInventoryStore(path: ":memory:")
    let pipeline = PhotosRelayPipeline(
      library: lib,
      inventoryStore: store,
      journal: try PublicationJournal(path: ":memory:"),
      stagingManager: StagingManager(
        rootURL: temp.appendingPathComponent("Staging"),
        minFreeBytes: 1_000_000,
        maxUsageBytes: 100_000_000,
        freeBytesProvider: { _ in 50_000_000_000 }
      ),
      primaryDestination: AtomicFilesystemDestination(
        id: "nas", name: "NAS", rootURL: temp.appendingPathComponent("Archive")),
      config: PhotosPipelineConfig(enabled: true, allowNetworkDownloadForCloudOriginals: false)
    )

    let report = try await pipeline.runPilot()
    #expect(report.pendingAssets == 1)
    #expect(report.revisionsCreated == 0)

    let counts = try store.countsSummary()
    #expect(counts.verifiedCount == 0)
    #expect(counts.pendingCount == 1)

    let rec = try #require(try store.asset(id: liveAsset.localIdentifier))
    #expect(rec.status == .pending)
    #expect(rec.pendingReason == .cloudOriginalMissing)
    #expect(rec.missingComponents == ["original.heic", "original_live.mov"])
  }

  @Test("Drill 7: Conflict never overwrites and source deletion retains archived files")
  func conflictAndSourceDeletionRetention() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let archiveRoot = temp.appendingPathComponent("Archive")
    let lib = MockPhotosLibraryProvider()
    let (a1, p1) = sampleAsset(id: "DDDDDDDD-1111-2222-3333-444444444444/L0/001")
    lib.upsertAsset(a1, componentPayloads: p1)

    let (a2, p2) = sampleAsset(id: "EEEEEEEE-1111-2222-3333-444444444444/L0/001")
    lib.upsertAsset(a2, componentPayloads: p2)

    let store = try PhotosInventoryStore(path: ":memory:")
    let dest = AtomicFilesystemDestination(id: "nas", name: "NAS", rootURL: archiveRoot)
    let pipeline = PhotosRelayPipeline(
      library: lib,
      inventoryStore: store,
      journal: try PublicationJournal(path: ":memory:"),
      stagingManager: StagingManager(
        rootURL: temp.appendingPathComponent("Staging"),
        minFreeBytes: 1_000_000,
        maxUsageBytes: 100_000_000,
        freeBytesProvider: { _ in 50_000_000_000 }
      ),
      primaryDestination: dest,
      config: PhotosPipelineConfig(enabled: true)
    )

    // First verify both assets
    let first = try await pipeline.runPilot()
    #expect(first.revisionsCreated == 2)

    // Pre-plant a conflicting next revision directory for a1
    let a1Rec = try #require(try store.asset(id: a1.localIdentifier))
    var a1Modified = a1
    a1Modified.caption = "Edited caption"
    let editedComp = ManifestComponent(
      role: "original_photo", filename: "original.heic",
      byteSize: Int64(p1["original.heic"]!.count),
      sha256: DigestUtils.sha256Hex(data: p1["original.heic"]!)
    )
    let expectedFP = try SidecarWriter.computeRevisionFingerprint(
      asset: a1Modified, componentDigests: [editedComp])
    let conflictRevName = SidecarWriter.revisionDirectoryName(
      revisionNumber: 2, fingerprint: expectedFP)
    let conflictDir =
      archiveRoot
      .appendingPathComponent(a1Rec.relativeAssetDir)
      .appendingPathComponent(conflictRevName)
    try FileManager.default.createDirectory(at: conflictDir, withIntermediateDirectories: true)
    let sentinelURL = conflictDir.appendingPathComponent("manifest.json")
    try Data("CORRUPT-OR-FOREIGN-CONTENT".utf8).write(to: sentinelURL)

    lib.upsertAsset(a1Modified, componentPayloads: p1)

    // Delete disposable test photo a2 at source!
    lib.removeAsset(localIdentifier: a2.localIdentifier)

    let second = try await pipeline.runPilot()
    #expect(second.conflictAssets == 1)
    #expect(second.retainedDeletedAssets == 1)

    // Conflict file was NOT overwritten!
    #expect(try String(contentsOf: sentinelURL, encoding: .utf8) == "CORRUPT-OR-FOREIGN-CONTENT")
    #expect(try store.asset(id: a1.localIdentifier)?.status == .conflict)

    // Source-deleted photo a2 retains its archive & passes SHA-256 verification!
    let a2Rec = try #require(try store.asset(id: a2.localIdentifier))
    #expect(a2Rec.status == .sourceDeletedRetained)
    let a2Ver = try await dest.verifyRevision(
      relativeAssetDir: a2Rec.relativeAssetDir,
      revisionName: try #require(a2Rec.currentRevisionName)
    )
    #expect(a2Ver.verified == true)
  }

  @Test(
    "Drill 8: .notDetermined Photos permission automatically prompts and proceeds when authorized")
  func notDeterminedAutoPromptsAndProceeds() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let lib = MockPhotosLibraryProvider(
      authState: .notDetermined,
      promptedAuthResult: .authorized
    )
    let (a1, p1) = sampleAsset(id: "BBBBBBBB-1111-2222-3333-444444444444/L0/001")
    lib.upsertAsset(a1, componentPayloads: p1)

    let archiveRoot = temp.appendingPathComponent("Archive")
    try FileManager.default.createDirectory(at: archiveRoot, withIntermediateDirectories: true)
    let dest = AtomicFilesystemDestination(
      id: "dest-prompt",
      name: "PromptTest",
      rootURL: archiveRoot,
      requireNetworkFilesystem: false
    )

    let pipeline = PhotosRelayPipeline(
      library: lib,
      inventoryStore: try PhotosInventoryStore(path: ":memory:"),
      journal: try PublicationJournal(path: ":memory:"),
      stagingManager: StagingManager(
        rootURL: temp.appendingPathComponent("Staging"),
        minFreeBytes: 1_000_000,
        maxUsageBytes: 100_000_000,
        freeBytesProvider: { _ in 50_000_000_000 }
      ),
      primaryDestination: dest,
      config: PhotosPipelineConfig(enabled: true, pilotAlbumName: "Drill")
    )

    let summary = try await pipeline.runPilot()
    #expect(summary.scannedAssets == 1)
    #expect(summary.revisionsCreated == 1)
    #expect(summary.pendingAssets == 0)
    #expect(await lib.authorizationStatus() == .authorized)
  }

  @Test("Drill 9: HTTP 401 auth failure maps to .error (never .destinationOffline) with API detail")
  func authErrorMapsToErrorNotOffline() async throws {
    actor RejectingImmichTransport: HTTPTransport {
      func send(_ request: URLRequest) async throws -> HTTPResponseData {
        if request.url?.path.hasSuffix("/api/server/ping") == true {
          return HTTPResponseData(statusCode: 200, body: Data(#"{"res":"pong"}"#.utf8))
        }
        return HTTPResponseData(
          statusCode: 401,
          body: Data(#"{"message":"Invalid API key token","error":"Unauthorized"}"#.utf8)
        )
      }
    }

    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let lib = MockPhotosLibraryProvider(authState: .authorized)
    let (a1, p1) = sampleAsset(id: "EEEEEEEE-1111-2222-3333-444444444444/L0/001")
    lib.upsertAsset(a1, componentPayloads: p1)

    let immich = ImmichDestination(
      id: "immich-401",
      name: "Immich 401",
      endpoints: [NetworkShareEndpoint(label: "LAN", shareURL: "http://192.0.2.10:2283")],
      credentialProvider: StaticImmichCredentialProvider("bad-key"),
      transport: RejectingImmichTransport(),
      indexFileURL: temp.appendingPathComponent("idx.json")
    )

    let pipeline = PhotosRelayPipeline(
      library: lib,
      inventoryStore: try PhotosInventoryStore(path: ":memory:"),
      journal: try PublicationJournal(path: ":memory:"),
      stagingManager: StagingManager(
        rootURL: temp.appendingPathComponent("Staging"),
        minFreeBytes: 1_000_000,
        maxUsageBytes: 100_000_000,
        freeBytesProvider: { _ in 50_000_000_000 }
      ),
      primaryDestination: immich,
      config: PhotosPipelineConfig(enabled: true)
    )

    do {
      _ = try await pipeline.runBoundedBackfill(batchSize: 5)
      Issue.record("Expected HTTP 401 error to be thrown")
    } catch let err as DestinationError {
      if case .httpError(let code, let detail) = err {
        #expect(code == 401)
        #expect(detail.contains("Invalid API key token"))
      } else {
        Issue.record("Expected DestinationError.httpError, got \(err)")
      }
    }

    let snap = await pipeline.healthSnapshot()
    #expect(snap.state == .error)
    #expect(snap.state != .destinationOffline)
    #expect(snap.activeOperation == "Authentication failed (HTTP 401)")
  }
}
