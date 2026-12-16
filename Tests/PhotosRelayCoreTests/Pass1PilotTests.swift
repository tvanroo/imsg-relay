import Foundation
import SQLite
import Testing

@testable import PhotosRelayCore
@testable import RelayCore

@Suite("Pass 1 Pilot Gate Tests")
struct Pass1PilotTests {
  private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("mac-relay-pass1-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func isoDate(_ raw: String) -> Date {
    let f = ISO8601DateFormatter()
    return f.date(from: raw) ?? Date()
  }

  @Test(
    "Pilot exports HEIC, video, Live Photo, RAW+JPEG, edits+.aae, backdated import, caption/location edit cleanly & idempotently"
  )
  func pass1PilotMatrixAndIdempotency() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let archiveRoot = temp.appendingPathComponent("ArchiveSMB")
    let stagingRoot = temp.appendingPathComponent("Staging")

    let mockLibrary = MockPhotosLibraryProvider()

    var pilotAssets: [(PhotosAssetDescriptor, [String: Data])] = []

    // 1. HEIC Photo
    pilotAssets.append(
      (
        PhotosAssetDescriptor(
          localIdentifier: "11111111-1111-1111-1111-111111111111/L0/001",
          creationDate: isoDate("2026-04-10T14:00:00Z"),
          mediaType: "image",
          albumNames: ["Pilot"],
          resources: [
            PhotosResourceDescriptor(
              resourceID: "r1", kind: .originalPhoto, archivedFilename: "original.heic",
              originalFilename: "IMG_0001.HEIC", uti: "public.heic")
          ]
        ),
        ["original.heic": Data("HEIC-BINARY-1".utf8)]
      ))

    // 2. Video
    pilotAssets.append(
      (
        PhotosAssetDescriptor(
          localIdentifier: "22222222-2222-2222-2222-222222222222/L0/001",
          creationDate: isoDate("2026-04-11T15:30:00Z"),
          mediaType: "video",
          resources: [
            PhotosResourceDescriptor(
              resourceID: "r2", kind: .originalVideo, archivedFilename: "original_video.mov",
              originalFilename: "IMG_0002.MOV", uti: "com.apple.quicktime-movie")
          ]
        ).withAlbums(["Pilot"]),
        ["original_video.mov": Data("MOV-VIDEO-BINARY-2".utf8)]
      ))

    // 3. Live Photo (.heic + paired .mov)
    pilotAssets.append(
      (
        PhotosAssetDescriptor(
          localIdentifier: "33333333-3333-3333-3333-333333333333/L0/001",
          creationDate: isoDate("2026-04-12T09:15:00Z"),
          mediaType: "image",
          mediaSubtypes: ["live_photo"],
          albumNames: ["Pilot"],
          resources: [
            PhotosResourceDescriptor(
              resourceID: "r3a", kind: .originalPhoto, archivedFilename: "original.heic",
              originalFilename: "IMG_0003.HEIC", uti: "public.heic"),
            PhotosResourceDescriptor(
              resourceID: "r3b", kind: .pairedLiveVideo, archivedFilename: "original_live.mov",
              originalFilename: "IMG_0003.MOV", uti: "com.apple.quicktime-movie"),
          ]
        ),
        [
          "original.heic": Data("LIVE-STILL-3".utf8),
          "original_live.mov": Data("LIVE-MOTION-3".utf8),
        ]
      ))

    // 4. RAW + JPEG pair
    pilotAssets.append(
      (
        PhotosAssetDescriptor(
          localIdentifier: "44444444-4444-4444-4444-444444444444/L0/001",
          creationDate: isoDate("2026-04-13T18:45:00Z"),
          mediaType: "image",
          albumNames: ["Pilot"],
          resources: [
            PhotosResourceDescriptor(
              resourceID: "r4a", kind: .originalPhoto, archivedFilename: "original.jpg",
              originalFilename: "DSC_0004.JPG", uti: "public.jpeg"),
            PhotosResourceDescriptor(
              resourceID: "r4b", kind: .alternateRawOrJpeg, archivedFilename: "alternate.dng",
              originalFilename: "DSC_0004.DNG", uti: "com.adobe.raw-image"),
          ]
        ),
        [
          "original.jpg": Data("JPEG-PAIR-4".utf8),
          "alternate.dng": Data("RAW-DNG-PAIR-4".utf8),
        ]
      ))

    // 5. Edited photo (original + edited full-size + .aae adjustment data)
    pilotAssets.append(
      (
        PhotosAssetDescriptor(
          localIdentifier: "55555555-5555-5555-5555-555555555555/L0/001",
          creationDate: isoDate("2026-04-14T10:00:00Z"),
          mediaType: "image",
          albumNames: ["Pilot"],
          resources: [
            PhotosResourceDescriptor(
              resourceID: "r5a", kind: .originalPhoto, archivedFilename: "original.heic",
              originalFilename: "IMG_0005.HEIC", uti: "public.heic"),
            PhotosResourceDescriptor(
              resourceID: "r5b", kind: .editedFullSizePhoto, archivedFilename: "edited.jpg",
              originalFilename: "FullSizeRender.jpg", uti: "public.jpeg"),
            PhotosResourceDescriptor(
              resourceID: "r5c", kind: .adjustmentData, archivedFilename: "adjustment.aae",
              originalFilename: "Adjustments.aae", uti: "com.apple.photos.adjustment-data"),
          ]
        ),
        [
          "original.heic": Data("EDITED-ORIG-5".utf8),
          "edited.jpg": Data("EDITED-RENDER-5".utf8),
          "adjustment.aae": Data("<plist>AAE-ADJUSTMENT-5</plist>".utf8),
        ]
      ))

    // 6. Backdated import (2018-06-15)
    pilotAssets.append(
      (
        PhotosAssetDescriptor(
          localIdentifier: "66666666-6666-6666-6666-666666666666/L0/001",
          creationDate: isoDate("2018-06-15T12:00:00Z"),
          mediaType: "image",
          albumNames: ["Pilot"],
          caption: "Scanned film negative backdated to 2018",
          resources: [
            PhotosResourceDescriptor(
              resourceID: "r6", kind: .originalPhoto, archivedFilename: "original.jpg",
              originalFilename: "FILM_1999.JPG", uti: "public.jpeg")
          ]
        ),
        ["original.jpg": Data("BACKDATED-FILM-6".utf8)]
      ))

    // 7. Location + caption edit
    let asset7Initial = PhotosAssetDescriptor(
      localIdentifier: "77777777-7777-7777-7777-777777777777/L0/001",
      creationDate: isoDate("2026-04-15T08:00:00Z"),
      mediaType: "image",
      isFavorite: true,
      latitude: 47.606200,
      longitude: -122.332100,
      altitude: 42.5,
      albumNames: ["Pilot"],
      caption: "Initial waterfront caption & GPS",
      title: "Morning Harbor",
      keywords: ["landscape", "water"],
      resources: [
        PhotosResourceDescriptor(
          resourceID: "r7", kind: .originalPhoto, archivedFilename: "original.heic",
          originalFilename: "IMG_0007.HEIC", uti: "public.heic")
      ]
    )
    pilotAssets.append((asset7Initial, ["original.heic": Data("GEO-CAPTION-7".utf8)]))

    for (desc, dataMap) in pilotAssets {
      mockLibrary.upsertAsset(desc, componentPayloads: dataMap)
    }

    let store = try PhotosInventoryStore(path: ":memory:")
    let journal = try PublicationJournal(path: ":memory:")
    let staging = StagingManager(
      rootURL: stagingRoot,
      minFreeBytes: 1_000_000,
      maxUsageBytes: 100_000_000,
      freeBytesProvider: { _ in 50_000_000_000 }
    )
    let dest = AtomicFilesystemDestination(
      id: "smb-pilot",
      name: "Pilot Archive",
      rootURL: archiveRoot,
      requireNetworkFilesystem: false
    )
    let pipeline = PhotosRelayPipeline(
      library: mockLibrary,
      inventoryStore: store,
      journal: journal,
      stagingManager: staging,
      primaryDestination: dest,
      config: PhotosPipelineConfig(enabled: true, pilotAlbumName: "Pilot")
    )

    // Pass 1 Run #1: export all 7 pilot items
    let run1 = try await pipeline.runPilot(albumName: "Pilot")
    #expect(run1.scannedAssets == 7)
    #expect(run1.revisionsCreated == 7)
    #expect(run1.skippedIdentical == 0)

    // Verify Apple-independent readability on disk:
    // - Backdated asset lands in 2018/06/2018-06-15_<shortID>/
    let backdatedRecord = try #require(
      try store.asset(id: "66666666-6666-6666-6666-666666666666/L0/001"))
    #expect(backdatedRecord.relativeAssetDir.hasPrefix("2018/06/2018-06-15_"))
    let backdatedRevDir =
      archiveRoot
      .appendingPathComponent(backdatedRecord.relativeAssetDir)
      .appendingPathComponent(try #require(backdatedRecord.currentRevisionName))
    let backdatedXMP = try XMPReader.parse(
      fileURL: backdatedRevDir.appendingPathComponent("metadata.xmp"))
    #expect(backdatedXMP.dateCreatedISO == "2018-06-15T12:00:00Z")
    #expect(backdatedXMP.description == "Scanned film negative backdated to 2018")

    // - Edited photo has original, edited.jpg, adjustment.aae, metadata.xmp, manifest.json verified
    let editedRec = try #require(try store.asset(id: "55555555-5555-5555-5555-555555555555/L0/001"))
    let editedVer = try await dest.verifyRevision(
      relativeAssetDir: editedRec.relativeAssetDir,
      revisionName: try #require(editedRec.currentRevisionName)
    )
    #expect(editedVer.verified == true)
    #expect(
      Set(editedVer.verifiedFiles)
        == Set(["original.heic", "edited.jpg", "adjustment.aae", "metadata.xmp"]))

    // - Live Photo & RAW+JPEG verified components
    let liveRec = try #require(try store.asset(id: "33333333-3333-3333-3333-333333333333/L0/001"))
    let liveVer = try await dest.verifyRevision(
      relativeAssetDir: liveRec.relativeAssetDir,
      revisionName: try #require(liveRec.currentRevisionName)
    )
    #expect(
      Set(liveVer.verifiedFiles) == Set(["original.heic", "original_live.mov", "metadata.xmp"]))

    let rawRec = try #require(try store.asset(id: "44444444-4444-4444-4444-444444444444/L0/001"))
    let rawVer = try await dest.verifyRevision(
      relativeAssetDir: rawRec.relativeAssetDir,
      revisionName: try #require(rawRec.currentRevisionName)
    )
    #expect(Set(rawVer.verifiedFiles) == Set(["original.jpg", "alternate.dng", "metadata.xmp"]))

    // - Asset 7 initial XMP GPS & Caption check
    let geoRec1 = try #require(try store.asset(id: "77777777-7777-7777-7777-777777777777/L0/001"))
    let rev1Name = try #require(geoRec1.currentRevisionName)
    let geoXMP1 = try XMPReader.parse(
      fileURL: archiveRoot.appendingPathComponent(geoRec1.relativeAssetDir).appendingPathComponent(
        rev1Name
      ).appendingPathComponent("metadata.xmp")
    )
    #expect(geoXMP1.title == "Morning Harbor")
    #expect(geoXMP1.description == "Initial waterfront caption & GPS")
    #expect(geoXMP1.gpsLatitude == 47.6062)
    #expect(geoXMP1.gpsLongitude == -122.3321)
    #expect(geoXMP1.favorite == true)

    // Pass 1 Run #2: exact same batch MUST produce ZERO duplicate revisions
    let run2 = try await pipeline.runPilot(albumName: "Pilot")
    #expect(run2.scannedAssets == 7)
    #expect(run2.revisionsCreated == 0)
    #expect(run2.skippedIdentical == 7)

    // Pass 1 Run #3: apply caption + location edit to Asset 7 -> advances only Asset 7 to rev-0002_*
    let asset7Updated = PhotosAssetDescriptor(
      localIdentifier: "77777777-7777-7777-7777-777777777777/L0/001",
      creationDate: isoDate("2026-04-15T08:00:00Z"),
      mediaType: "image",
      isFavorite: true,
      latitude: 45.515200,
      longitude: -122.678400,
      altitude: 15.0,
      albumNames: ["Pilot"],
      caption: "Corrected waterfront caption after GPS pin update",
      title: "Morning Harbor",
      keywords: ["landscape", "water", "edited"],
      resources: [
        PhotosResourceDescriptor(
          resourceID: "r7", kind: .originalPhoto, archivedFilename: "original.heic",
          originalFilename: "IMG_0007.HEIC", uti: "public.heic")
      ]
    )
    mockLibrary.upsertAsset(
      asset7Updated, componentPayloads: ["original.heic": Data("GEO-CAPTION-7".utf8)])

    let run3 = try await pipeline.runPilot(albumName: "Pilot")
    #expect(run3.revisionsCreated == 1)
    #expect(run3.skippedIdentical == 6)

    let geoRec2 = try #require(try store.asset(id: "77777777-7777-7777-7777-777777777777/L0/001"))
    let rev2Name = try #require(geoRec2.currentRevisionName)
    #expect(rev2Name.hasPrefix("rev-0002_"))
    #expect(rev2Name != rev1Name)
    // Confirm rev-0001 remained untouched on disk alongside rev-0002
    let rev1StillValid = try await dest.verifyRevision(
      relativeAssetDir: geoRec2.relativeAssetDir, revisionName: rev1Name)
    let rev2Valid = try await dest.verifyRevision(
      relativeAssetDir: geoRec2.relativeAssetDir, revisionName: rev2Name)
    #expect(rev1StillValid.verified)
    #expect(rev2Valid.verified)
    let geoXMP2 = try XMPReader.parse(
      fileURL: archiveRoot.appendingPathComponent(geoRec2.relativeAssetDir).appendingPathComponent(
        rev2Name
      ).appendingPathComponent("metadata.xmp")
    )
    #expect(geoXMP2.description == "Corrected waterfront caption after GPS pin update")
    #expect(geoXMP2.gpsLatitude == 45.5152)
    #expect(geoXMP2.keywords.contains("edited"))
  }
}

// MARK: - Read-only Photos metadata enrichment

extension Pass1PilotTests {
  @Test(
    "LivePhotosSQLiteEnricher extracts captions, titles, and keywords read-only from Photos.sqlite schema"
  )
  func photosSQLiteEnrichmentReadOnly() async throws {
    let temp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: temp) }

    let dbURL = temp.appendingPathComponent("Photos.sqlite")
    let db = try Connection(dbURL.path)
    try db.execute(
      """
      CREATE TABLE ZASSET (Z_PK INTEGER PRIMARY KEY, ZUUID TEXT, ZADDITIONALATTRIBUTES INTEGER);
      CREATE TABLE ZADDITIONALASSETATTRIBUTES (Z_PK INTEGER PRIMARY KEY, ZASSET INTEGER, ZTITLE TEXT, ZASSETDESCRIPTION INTEGER);
      CREATE TABLE ZASSETDESCRIPTION (Z_PK INTEGER PRIMARY KEY, ZLONGDESCRIPTION TEXT);
      CREATE TABLE ZKEYWORD (Z_PK INTEGER PRIMARY KEY, ZTITLE TEXT);
      CREATE TABLE Z_1KEYWORDS (Z_1ADDITIONALASSETATTRIBUTES INTEGER, Z_40KEYWORDS INTEGER);

      INSERT INTO ZASSETDESCRIPTION VALUES (10, 'Sunset over the ferry dock');
      INSERT INTO ZADDITIONALASSETATTRIBUTES VALUES (100, 1, 'Ferry Crossing', 10);
      INSERT INTO ZASSET VALUES (1, 'AABBCCDD-1111-2222-3333-444455556666', 100);
      INSERT INTO ZKEYWORD VALUES (5, 'ferry'), (6, 'sunset');
      INSERT INTO Z_1KEYWORDS VALUES (100, 5), (100, 6);
      """)

    let enricher = LivePhotosSQLiteEnricher(databasePath: dbURL.path)
    let (records, overall) = await enricher.metadataByUUID(for: [
      "AABBCCDD-1111-2222-3333-444455556666"
    ])
    #expect(overall == .enriched)
    let rec = try #require(records["AABBCCDD-1111-2222-3333-444455556666"])
    #expect(rec.title == "Ferry Crossing")
    #expect(rec.caption == "Sunset over the ferry dock")
    #expect(rec.keywords == ["ferry", "sunset"])

    let missing = LivePhotosSQLiteEnricher(
      databasePath: temp.appendingPathComponent("missing.sqlite").path)
    let (_, missingStatus) = await missing.metadataByUUID(for: ["X"])
    if case .databaseUnavailable = missingStatus {
      // expected
    } else {
      Issue.record("Expected databaseUnavailable, got \(missingStatus)")
    }
  }
}

extension PhotosAssetDescriptor {
  fileprivate func withAlbums(_ albums: [String]) -> PhotosAssetDescriptor {
    PhotosAssetDescriptor(
      localIdentifier: localIdentifier,
      creationDate: creationDate,
      modificationDate: modificationDate,
      mediaType: mediaType,
      mediaSubtypes: mediaSubtypes,
      isFavorite: isFavorite,
      isHidden: isHidden,
      isTrashed: isTrashed,
      latitude: latitude,
      longitude: longitude,
      altitude: altitude,
      albumNames: albums,
      caption: caption,
      title: title,
      keywords: keywords,
      metadataEnrichmentStatus: metadataEnrichmentStatus,
      resources: resources
    )
  }
}
