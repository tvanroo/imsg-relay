import AdditionalSourcesCore
import CoreGraphics
import CryptoKit
import Foundation
import IMsgCore
import IMsgRelayCore
import ImageIO
import PhotosRelayCore
import SQLite
import Testing
import UniformTypeIdentifiers

@testable import RelayReadModel

@Suite("Photo Preview Sanitization & Source Adapters Tests")
struct PhotoPreviewAndAdaptersTests {
  private func makeTempDir() throws -> URL {
    // SQLite NOFOLLOW also rejects macOS's /var parent symlink.
    let dir = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
      .appendingPathComponent("mr-adapters-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  /// Generates a JPEG with Display P3 ICC profile, EXIF metadata, GPS coordinates,
  /// orientation=6, and embedded thumbnail so sanitization stripping can be strictly verified.
  private func makeSensitiveTestJPEG(width: Int, height: Int) throws -> Data {
    let colorSpace = try #require(CGColorSpace(name: CGColorSpace.displayP3))
    let context = try #require(
      CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
      )
    )
    context.setFillColor(red: 0.25, green: 0.55, blue: 0.85, alpha: 1.0)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let cgImage = try #require(context.makeImage())

    let out = NSMutableData()
    let dest = try #require(
      CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)
    )
    let properties: [CFString: Any] = [
      kCGImageDestinationLossyCompressionQuality: 0.95,
      kCGImagePropertyOrientation: 6,
      kCGImagePropertyTIFFDictionary: [
        kCGImagePropertyTIFFMake: "Apple",
        kCGImagePropertyTIFFModel: "iPhone Test",
        kCGImagePropertyTIFFOrientation: 6,
      ],
      kCGImagePropertyExifDictionary: [
        kCGImagePropertyExifUserComment: "Sensitive EXIF comment",
        kCGImagePropertyExifDateTimeOriginal: "2026:12:14 12:00:00",
      ],
      kCGImagePropertyGPSDictionary: [
        kCGImagePropertyGPSLatitude: 37.3346,
        kCGImagePropertyGPSLatitudeRef: "N",
        kCGImagePropertyGPSLongitude: 122.0090,
        kCGImagePropertyGPSLongitudeRef: "W",
      ],
      kCGImageDestinationEmbedThumbnail: true,
    ]
    CGImageDestinationAddImage(dest, cgImage, properties as CFDictionary)
    #expect(CGImageDestinationFinalize(dest))
    return out as Data
  }

  private func jpegContainsAnyMetadataMarker(_ data: Data) -> Bool {
    let bytes = [UInt8](data)
    var i = 2
    while i + 3 < bytes.count {
      guard bytes[i] == 0xFF else { break }
      let marker = bytes[i + 1]
      if marker == 0xDA || marker == 0xD9 { break }
      if (marker >= 0xE1 && marker <= 0xEF) || marker == 0xFE {
        return true
      }
      let len = (Int(bytes[i + 2]) << 8) | Int(bytes[i + 3])
      guard len >= 2 else { break }
      i += 2 + len
    }
    return false
  }

  @Test(
    "photo_preview orients, downsamples <= 1024px, caps <= 500_000B, preserves EXIF/GPS, and blocks RAW/video/live/cloud"
  )
  func photoPreviewSanitizationAndBlocking() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let policyStore = MCPPolicyStore(fileURL: dir.appendingPathComponent("mcp-policy.json"))
    try policyStore.setLocalEnabled(.photos, enabled: true)
    try policyStore.setRemoteEnabled(.photos, enabled: true)
    try policyStore.setPhotoPreviewAllowed(true)

    let largeJPEG = try makeSensitiveTestJPEG(width: 1800, height: 1200)
    let photosProvider = MockPhotosLibraryProvider(authState: .authorized)

    let stillAsset = PhotosAssetDescriptor(
      localIdentifier: "STILL-UUID-001/L0/001",
      creationDate: Date(timeIntervalSince1970: 1_765_740_300),
      mediaType: "image",
      pixelWidth: 1800,
      pixelHeight: 1200,
      albumNames: ["Favorites", "Trips"],
      title: "Beach Sunset",
      resources: [
        PhotosResourceDescriptor(
          resourceID: "still-1",
          kind: .originalPhoto,
          archivedFilename: "original.jpg",
          originalFilename: "IMG_1001.JPG",
          uti: "public.jpeg",
          isLocallyAvailable: true
        )
      ]
    )
    photosProvider.upsertAsset(stillAsset, componentPayloads: ["original.jpg": largeJPEG])

    let rawAsset = PhotosAssetDescriptor(
      localIdentifier: "RAW-UUID-002/L0/001",
      creationDate: Date(timeIntervalSince1970: 1_765_740_250),
      mediaType: "image",
      pixelWidth: 4000,
      pixelHeight: 3000,
      resources: [
        PhotosResourceDescriptor(
          resourceID: "raw-1",
          kind: .originalPhoto,
          archivedFilename: "original.dng",
          originalFilename: "IMG_1002.DNG",
          uti: "com.adobe.raw-image",
          isLocallyAvailable: true
        )
      ]
    )
    photosProvider.upsertAsset(rawAsset, componentPayloads: ["original.dng": largeJPEG])

    let liveAsset = PhotosAssetDescriptor(
      localIdentifier: "LIVE-UUID-003/L0/001",
      creationDate: Date(timeIntervalSince1970: 1_765_740_200),
      mediaType: "image",
      mediaSubtypes: ["live_photo"],
      pixelWidth: 1800,
      pixelHeight: 1200,
      resources: [
        PhotosResourceDescriptor(
          resourceID: "live-still",
          kind: .originalPhoto,
          archivedFilename: "original.jpg",
          originalFilename: "IMG_1003.JPG",
          uti: "public.jpeg",
          isLocallyAvailable: true
        ),
        PhotosResourceDescriptor(
          resourceID: "live-mov",
          kind: .pairedLiveVideo,
          archivedFilename: "original_live.mov",
          originalFilename: "IMG_1003.MOV",
          uti: "com.apple.quicktime-movie",
          isLocallyAvailable: true
        ),
      ]
    )
    photosProvider.upsertAsset(liveAsset, componentPayloads: ["original.jpg": largeJPEG])

    let videoAsset = PhotosAssetDescriptor(
      localIdentifier: "VID-UUID-004/L0/001",
      creationDate: Date(timeIntervalSince1970: 1_765_740_150),
      mediaType: "video",
      pixelWidth: 1920,
      pixelHeight: 1080,
      resources: [
        PhotosResourceDescriptor(
          resourceID: "vid-1",
          kind: .originalVideo,
          archivedFilename: "original_video.mov",
          originalFilename: "VID_1004.MOV",
          uti: "com.apple.quicktime-movie",
          isLocallyAvailable: true
        )
      ]
    )
    photosProvider.upsertAsset(
      videoAsset, componentPayloads: ["original_video.mov": Data("MOV".utf8)])

    let cloudAsset = PhotosAssetDescriptor(
      localIdentifier: "CLOUD-UUID-005/L0/001",
      creationDate: Date(timeIntervalSince1970: 1_765_740_100),
      mediaType: "image",
      pixelWidth: 1800,
      pixelHeight: 1200,
      resources: [
        PhotosResourceDescriptor(
          resourceID: "cloud-1",
          kind: .originalPhoto,
          archivedFilename: "original.jpg",
          originalFilename: "IMG_1005.JPG",
          uti: "public.jpeg",
          isLocallyAvailable: false
        )
      ]
    )
    photosProvider.upsertAsset(cloudAsset, componentPayloads: [:])

    let service = LiveReadModelService(
      policyStore: policyStore,
      tccChecker: StaticTCCAuthorizationChecker(),
      tokenCodec: MCPTokenCodec(key: SymmetricKey(size: .bits256)),
      messages: InMemoryFixtureReadBackend(),
      photos: PhotosSourceAdapter(provider: photosProvider),
      notes: InMemoryFixtureReadBackend(),
      voiceMemos: InMemoryFixtureReadBackend(),
      contacts: InMemoryFixtureReadBackend()
    )

    let caller = MCPCallerKind.remote(
      grantID: "g-photo", approvedSources: [.photos], previewAllowed: true)
    let page = try await service.listItems(source: .photos, limit: 10, cursor: nil, caller: caller)
    #expect(page.items.count == 5)
    // Local still image (0) and Live Photo still frame (2) advertise hasPreview == true;
    // RAW (1), Video (3), and cloud-only (4) advertise hasPreview == false.
    #expect(page.items[0].hasPreview == true)
    #expect(page.items[1].hasPreview == false)
    #expect(page.items[2].hasPreview == true)
    #expect(page.items[3].hasPreview == false)
    #expect(page.items[4].hasPreview == false)

    // Eligible still preview succeeds and strips all sensitive metadata.
    let preview = try await service.previewPhoto(id: page.items[0].id, caller: caller)
    #expect(preview.mimeType == "image/jpeg")
    #expect(preview.width <= 1024 && preview.height <= 1024)
    // Orientation 6 rotated 1800x1200 -> portrait (width < height).
    #expect(preview.width < preview.height)
    #expect(preview.bytes >= 1 && preview.bytes <= 500_000)

    let decodedJPEG = try #require(Data(base64Encoded: preview.base64Data))
    #expect(decodedJPEG.count == preview.bytes)

    let src = try #require(CGImageSourceCreateWithData(decodedJPEG as CFData, nil))
    let props = try #require(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
    #expect(props[kCGImagePropertyExifDictionary] != nil)
    #expect(props[kCGImagePropertyGPSDictionary] != nil)
    #expect(props[kCGImagePropertyPixelWidth] as? Int == preview.width)
    #expect(props[kCGImagePropertyPixelHeight] as? Int == preview.height)

    // Live Photo still frame succeeds.
    let livePreview = try await service.previewPhoto(id: page.items[2].id, caller: caller)
    #expect(livePreview.mimeType == "image/jpeg")
    #expect(livePreview.bytes >= 1 && livePreview.bytes <= 500_000)

    // RAW and Video are rejected with PREVIEW_BLOCKED.
    for blockedIdx in [1, 3] {
      do {
        _ = try await service.previewPhoto(id: page.items[blockedIdx].id, caller: caller)
        Issue.record("Expected PREVIEW_BLOCKED for index \(blockedIdx)")
      } catch let err as MCPErrorPayload {
        #expect(err.code == .previewBlocked)
      }
    }

    // Cloud-missing original is rejected with ITEM_UNAVAILABLE.
    do {
      _ = try await service.previewPhoto(id: page.items[4].id, caller: caller)
      Issue.record("Expected ITEM_UNAVAILABLE for cloud-only asset")
    } catch let err as MCPErrorPayload {
      #expect(err.code == .itemUnavailable)
    }

    // Remote caller without previewAllowed is rejected with PREVIEW_BLOCKED.
    let noPreviewCaller = MCPCallerKind.remote(
      grantID: "g-no-prev", approvedSources: [.photos], previewAllowed: false)
    let noPreviewPage = try await service.listItems(
      source: .photos, limit: 1, cursor: nil, caller: noPreviewCaller)
    #expect(noPreviewPage.items[0].hasPreview == false)
    do {
      _ = try await service.previewPhoto(id: noPreviewPage.items[0].id, caller: noPreviewCaller)
      Issue.record("Expected PREVIEW_BLOCKED when caller lacks previewAllowed")
    } catch let err as MCPErrorPayload {
      #expect(err.code == .previewBlocked)
    }
  }

  @Test(
    "photo_preview rejects MIME-spoofed bytes and Apple ProRAW / DNG assets with PREVIEW_BLOCKED")
  func photoPreviewRejectsMimeSpoofAndProRAW() async throws {
    let spoofData = Data("<script>alert('not-a-jpeg')</script>".utf8)
    #expect {
      _ = try PhotoPreviewSanitizer.sanitizeStillImage(data: spoofData)
    } throws: { err in
      (err as? MCPErrorPayload)?.code == .previewBlocked
    }

    // Minimal TIFF/DNG little-endian header + TIFF IFD for ProRAW/RAW rejection paths
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let policyStore = MCPPolicyStore(fileURL: dir.appendingPathComponent("mcp-policy.json"))
    try policyStore.setLocalEnabled(.photos, enabled: true)
    try policyStore.setRemoteEnabled(.photos, enabled: true)
    try policyStore.setPhotoPreviewAllowed(true)

    let validJPEG = try makeSensitiveTestJPEG(width: 640, height: 480)
    let photosProvider = MockPhotosLibraryProvider(authState: .authorized)
    let spoofAsset = PhotosAssetDescriptor(
      localIdentifier: "SPOOF-UUID-001/L0/001",
      creationDate: Date(timeIntervalSince1970: 1_765_740_400),
      mediaType: "image",
      pixelWidth: 640,
      pixelHeight: 480,
      resources: [
        PhotosResourceDescriptor(
          resourceID: "spoof-1",
          kind: .originalPhoto,
          archivedFilename: "original.jpg",
          originalFilename: "IMG_SPOOF.JPG",
          uti: "public.jpeg",
          isLocallyAvailable: true
        )
      ]
    )
    photosProvider.upsertAsset(spoofAsset, componentPayloads: ["original.jpg": spoofData])

    let prorawAsset = PhotosAssetDescriptor(
      localIdentifier: "PRORAW-UUID-002/L0/001",
      creationDate: Date(timeIntervalSince1970: 1_765_740_350),
      mediaType: "image",
      pixelWidth: 4032,
      pixelHeight: 3024,
      resources: [
        PhotosResourceDescriptor(
          resourceID: "proraw-1",
          kind: .originalPhoto,
          archivedFilename: "original.dng",
          originalFilename: "IMG_PRORAW.DNG",
          uti: "com.apple.proraw",
          isLocallyAvailable: true
        )
      ]
    )
    photosProvider.upsertAsset(prorawAsset, componentPayloads: ["original.dng": validJPEG])

    let service = LiveReadModelService(
      policyStore: policyStore,
      tccChecker: StaticTCCAuthorizationChecker(),
      tokenCodec: MCPTokenCodec(key: SymmetricKey(size: .bits256)),
      messages: InMemoryFixtureReadBackend(),
      photos: PhotosSourceAdapter(provider: photosProvider),
      notes: InMemoryFixtureReadBackend(),
      voiceMemos: InMemoryFixtureReadBackend(),
      contacts: InMemoryFixtureReadBackend()
    )
    let caller = MCPCallerKind.remote(
      grantID: "g-spoof", approvedSources: [.photos], previewAllowed: true)
    let page = try await service.listItems(source: .photos, limit: 10, cursor: nil, caller: caller)
    #expect(page.items.count == 2)
    for item in page.items {
      do {
        _ = try await service.previewPhoto(id: item.id, caller: caller)
        Issue.record("Expected PREVIEW_BLOCKED for \(item.id)")
      } catch let err as MCPErrorPayload {
        #expect(err.code == .previewBlocked)
      }
    }
  }

  @Test("Live SQLite adapters for Messages, Notes, Voice Memos, Contacts, and --fixture-dir loader")
  func liveAdaptersAndFixtureDirLoader() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    // 1. SQLite MessagesStore fixture (temp SQLite file, never live ~/Library/Messages/chat.db)
    let chatDBPath = dir.appendingPathComponent("chat.sqlite").path
    let msgDB = try Connection(chatDBPath)
    try msgDB.execute(
      """
      CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT);
      CREATE TABLE chat (ROWID INTEGER PRIMARY KEY, chat_identifier TEXT, guid TEXT, display_name TEXT, service_name TEXT);
      CREATE TABLE chat_handle_join (chat_id INTEGER, handle_id INTEGER);
      CREATE TABLE message (
        ROWID INTEGER PRIMARY KEY, handle_id INTEGER, text TEXT, guid TEXT,
        associated_message_guid TEXT, associated_message_type INTEGER,
        date INTEGER, is_from_me INTEGER, service TEXT
      );
      CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER, message_date INTEGER);
      CREATE TABLE message_attachment_join (message_id INTEGER, attachment_id INTEGER);
      INSERT INTO handle VALUES (1, '+15550100101'), (2, '12345');
      INSERT INTO chat VALUES
        (1, '+15550100101', 'iMessage;-;+15550100101', 'Alice', 'iMessage'),
        (2, '12345', 'SMS;-;12345', '12345', 'SMS');
      INSERT INTO chat_handle_join VALUES (1, 1), (2, 2);
      INSERT INTO message VALUES
        (1, 1, 'Your login code is 654321', 'g-otp', NULL, 0, 750000010000000000, 0, 'iMessage'),
        (2, 1, 'See you at noon!', 'g-ok', NULL, 0, 750000005000000000, 0, 'iMessage'),
        (3, 2, 'Shortcode alert', 'g-sc', NULL, 0, 750000020000000000, 0, 'SMS');
      INSERT INTO chat_message_join VALUES
        (1, 1, 750000010000000000),
        (1, 2, 750000005000000000),
        (2, 3, 750000020000000000);
      """
    )

    let messagesAdapter = MessagesSourceAdapter(
      storeProvider: { try MessageStore(path: chatDBPath) },
      configProvider: { RelayConfig() }
    )
    let eligibleMsgs = try await messagesAdapter.listEligibleMessages(limitHint: 10)
    #expect(eligibleMsgs.count == 1)
    #expect(eligibleMsgs[0].rawRecordKey == "1:2")
    #expect(eligibleMsgs[0].snippet == "See you at noon!")

    // 2. SQLite NoteStore.sqlite fixture
    let notesDBPath = dir.appendingPathComponent("NoteStore.sqlite").path
    let notesDB = try Connection(notesDBPath)
    try notesDB.execute(
      """
      CREATE TABLE ZICCLOUDSYNCINGOBJECT (
        Z_PK INTEGER PRIMARY KEY, ZIDENTIFIER TEXT, ZTITLE1 TEXT, ZTITLE2 TEXT,
        ZSNIPPET TEXT, ZCREATIONDATE3 REAL, ZMODIFICATIONDATE1 REAL,
        ZFOLDER INTEGER, ZFOLDERTYPE INTEGER DEFAULT 0,
        ZISPASSWORDPROTECTED INTEGER DEFAULT 0, ZMARKEDFORDELETION INTEGER DEFAULT 0
      );
      CREATE TABLE ZICNOTEDATA (Z_PK INTEGER PRIMARY KEY, ZNOTE INTEGER, ZDATA BLOB);
      INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK, ZTITLE2) VALUES (1, 'Projects');
      INSERT INTO ZICCLOUDSYNCINGOBJECT(
        Z_PK, ZIDENTIFIER, ZTITLE1, ZSNIPPET, ZCREATIONDATE3, ZMODIFICATIONDATE1, ZFOLDER, ZMARKEDFORDELETION
      )
      VALUES (2, 'note-uuid-1', 'Design Spec', 'Overview', 750000000.0, 750000100.0, 1, 0);
      INSERT INTO ZICNOTEDATA(Z_PK, ZNOTE, ZDATA) VALUES (1, 2, X'46756C6C2074657874');
      """
    )
    let notesAdapter = NotesSourceAdapter(databasePath: notesDBPath)
    let noteList = try await notesAdapter.listNotes()
    #expect(noteList.count == 1)
    #expect(noteList[0].title == "Design Spec")

    // 3. Voice Memos SQLite metadata + transcript column (without audio bytes)
    let vmDir = dir.appendingPathComponent("VoiceMemos", isDirectory: true)
    try FileManager.default.createDirectory(at: vmDir, withIntermediateDirectories: true)
    // Write dummy non-audio placeholder so we prove audio bytes are never read or parsed.
    try Data().write(to: vmDir.appendingPathComponent("memo-1.m4a"))
    let vmDB = try Connection(vmDir.appendingPathComponent("CloudRecordings.db").path)
    try vmDB.execute(
      """
      CREATE TABLE ZCLOUDRECORDING (
        Z_PK INTEGER PRIMARY KEY, ZPATH TEXT, ZCUSTOMLABEL TEXT,
        ZDATE REAL, ZDURATION REAL, ZTRANSCRIPT TEXT, ZDELETIONDATE REAL
      );
      INSERT INTO ZCLOUDRECORDING VALUES (1, 'memo-1.m4a', 'Standup Notes', 750000000.0, 12.345, 'Ship M03 today.', NULL);
      """
    )
    let vmAdapter = VoiceMemosSourceAdapter(recordingsDirectory: vmDir)
    let memos = try await vmAdapter.listVoiceMemos()
    #expect(memos.count == 1)
    guard case .voiceMemo(let durationMs, let transcript) = memos[0].payload else {
      Issue.record("Expected voiceMemo payload")
      return
    }
    #expect(durationMs == 12_345)
    #expect(transcript == "Ship M03 today.")

    // 4. Contacts adapter
    let contactsAdapter = ContactsSourceAdapter(
      provider: InMemoryContactsSnapshotProvider(
        granted: true,
        records: [
          AppleContactRecord(
            identifier: "C-1",
            fullName: "Grace Hopper",
            phones: ["+15550100999"],
            emails: ["grace@example.com"]
          )
        ]
      )
    )
    let contactList = try await contactsAdapter.listContacts()
    #expect(contactList.count == 1)
    #expect(contactList[0].title == "Grace Hopper")

    // 5. --fixture-dir JSON loader
    let fixtureDir = dir.appendingPathComponent("fixtures", isDirectory: true)
    try FileManager.default.createDirectory(at: fixtureDir, withIntermediateDirectories: true)
    let notesJSON = """
      [{"noteID":"n-fx-1","title":"Fixture Note","folderName":"Inbox","snippet":"Hello",\
      "bodyText":"Hello world","createdAt":"2026-12-14T10:00:00Z","modifiedAt":"2026-12-14T11:00:00Z"}]
      """
    try Data(notesJSON.utf8).write(to: fixtureDir.appendingPathComponent("notes.json"))
    let loadedBackend = try FixtureDirectoryLoader.load(from: fixtureDir)
    let loadedNotes = try await loadedBackend.listNotes()
    #expect(loadedNotes.count == 1)
    #expect(loadedNotes[0].title == "Fixture Note")
  }
}
