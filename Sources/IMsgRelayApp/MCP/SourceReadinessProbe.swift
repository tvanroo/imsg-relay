@preconcurrency import Contacts
import Foundation
import IMsgCore
import Photos
import PhotosRelayCore
import RelayCore
import RelayReadModel

/// Invoked by Check Setup, never by discovery, background delivery or a remote request.
/// Keep checks independent of the app’s export paths and never treat a library as an assistant grant.
struct SourceReadinessProbe: Sendable {
  let source: MCPSource
  let messagesPath: String?
  let photosPath: String
  let bookmarks: [String: Data]
  let checker: any TCCAuthorizationChecking

  func check() async -> (TCCAuthorizationStatus, SourceReadiness) {
    if let problem = SourceReadiness.unsupportedInBuild(source) { return (.restricted, problem) }
    if source == .immich { return await immich() }
    let reader = source.isExpanded ? LiveScopedReaders.make()[source] : nil
    let status: TCCAuthorizationStatus
    if source == .folders {
      let selection = MCPResourceSelection(resourceIDs: Set(bookmarks.keys), bookmarks: bookmarks)
      status = await reader?.status(for: selection) ?? .notDetermined
    } else if source == .messages, let messagesPath {
      status = await LiveTCCAuthorizationChecker(messagesDBPath: messagesPath).status(for: source)
    } else {
      status = await checker.status(for: source)
    }
    if let problem = SourceReadiness.access(status, source: source) { return (status, problem) }
    do {
      try Task.checkCancellation()
      return (status, try await available(reader: reader))
    } catch {
      return (error as? ReaderError == .denied ? .denied : status, .failure(error))
    }
  }

  private func available(reader: (any MCPScopedSourceReading)?) async throws -> SourceReadiness {
    switch source {
    case .messages:
      let path = NSString(string: messagesPath ?? MessageStore.defaultPath).expandingTildeInPath
      _ = try LiveScopedReaders.checkDatabase(
        URL(fileURLWithPath: path), table: "message", columns: ["date", "service"])
      return SourceReadiness(
        .reachable,
        "The Messages database is readable. Check a known conversation within your filters.")
    case .notes:
      _ = try LiveScopedReaders.checkDatabase(
        URL(fileURLWithPath: AdditionalSourcesConfig.defaultNotesDatabasePath),
        table: "ZICCLOUDSYNCINGOBJECT", columns: ["Z_PK", "ZTITLE1"])
      return SourceReadiness(
        .reachable, "The Notes database is readable. Confirm an eligible note in the app.")
    case .voiceMemos:
      return voiceMemos()
    case .contacts:
      return try contacts()
    case .photos:
      return try await photos()
    case .folders:
      return SourceReadiness(
        .ready,
        "The chosen folders are accessible. Individual files are checked when you read them.")
    case .immich:
      throw ReaderError.unavailable
    case .safari, .whatsapp, .mail, .podcasts, .books, .callHistory:
      guard let reader else { throw ReaderError.unsupported }
      let resources = try await reader.resources()
      return .resourceList(!resources.isEmpty, source: source)
    }
  }

  /// Check only identifiers and stop at the first permitted record. Do not load a contact snapshot.
  private func contacts() throws -> SourceReadiness {
    guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else {
      throw ReaderError.denied
    }
    let request = CNContactFetchRequest(keysToFetch: [CNContactIdentifierKey as CNKeyDescriptor])
    var found = false
    try CNContactStore().enumerateContacts(with: request) { _, stop in
      found = true
      stop.pointee = true
    }
    return .sample(found, detail: "A contact is available to Mac Relay.")
  }

  private func photos() async throws -> SourceReadiness {
    let library = LivePhotosLibraryProvider(
      metadataEnricher: LivePhotosSQLiteEnricher(databasePath: photosPath))
    let status = await library.authorizationStatus()
    guard status.canReadAssets else { throw ReaderError.denied }
    let options = PHFetchOptions()
    options.fetchLimit = 1
    options.includeHiddenAssets = false
    guard
      let identifier = PHAsset.fetchAssets(with: .image, options: options).firstObject?
        .localIdentifier
    else {
      return .sample(false, detail: "")
    }
    try Task.checkCancellation()
    let preview = try await library.loadLocalCachedPreviewData(
      forAssetID: identifier, maxPixelDimension: 64)
    let detail =
      preview == nil
      ? "Photo metadata is available. No local preview was found for the sample."
      : "Photo metadata and a local preview are available. Original availability is unknown."
    return SourceReadiness(status == .limited || preview == nil ? .limited : .ready, detail)
  }

  private func voiceMemos() -> SourceReadiness {
    let root = URL(fileURLWithPath: AdditionalSourcesConfig.defaultVoiceMemosPath)
    let indexReadable =
      (try? LiveScopedReaders.checkDatabase(
        root.appendingPathComponent("CloudRecordings.db"), table: "ZCLOUDRECORDING",
        columns: ["ZPATH"])) != nil
    let contents = FileManager.default.enumerator(
      at: root, includingPropertiesForKeys: nil,
      options: [.skipsHiddenFiles, .skipsPackageDescendants, .skipsSubdirectoryDescendants])
    var media = false
    if let contents {
      for case let url as URL in contents.prefix(64) {
        guard ["aac", "m4a", "mp4", "wav", "caf"].contains(url.pathExtension.lowercased()),
          let info = try? url.resourceValues(forKeys: [
            .isRegularFileKey, .isSymbolicLinkKey, .isUbiquitousItemKey,
          ]),
          info.isRegularFile == true, info.isSymbolicLink == false, info.isUbiquitousItem != true,
          FileManager.default.isReadableFile(atPath: url.path)
        else { continue }
        media = true
        break
      }
    }
    if media && indexReadable {
      return SourceReadiness(
        .reachable,
        "The index is readable and the folder includes an audio file. Check a known recording and transcript in Voice Memos."
      )
    }
    if media {
      return SourceReadiness(
        .limited, "An audio file is present. The metadata index couldn’t be confirmed.")
    }
    if indexReadable {
      return SourceReadiness(
        .limited, "The index is readable. No local audio file was found in this sample.")
    }
    return .sample(false, detail: "")
  }

  private func immich() async -> (TCCAuthorizationStatus, SourceReadiness) {
    let client = LiveImmichSourceAdapter()
    guard await client.isConfigured() else {
      return (
        .notDetermined,
        SourceReadiness(
          .configure, "Select an enabled Immich library for assistant access in Connections.")
      )
    }
    do {
      let records = try await client.listImmich(limit: 1)
      return (
        .authorized,
        .sample(!records.isEmpty, detail: "Immich responded with metadata for an eligible item.")
      )
    } catch let error as MCPErrorPayload where error.code == .tccRequired {
      return (
        .denied,
        SourceReadiness(
          .permission, "Check the saved Immich key and its read permissions in Connections.")
      )
    } catch {
      return (
        .notDetermined,
        SourceReadiness(
          .unavailable, "Immich is configured. Check the server address, network and VPN.")
      )
    }
  }

  static func voicemail() async -> SourceReadiness {
    do {
      try Task.checkCancellation()
      let items = try VoicemailSource.live.page(cursor: nil).items
      try Task.checkCancellation()
      return voicemailSample(items)
    } catch ReaderError.tooLarge {
      return SourceReadiness(
        .limited,
        "This Mac’s voicemail library is too large to check safely. You can still use Call History without voicemail."
      )
    } catch ReaderError.unsupported {
      return SourceReadiness(
        .unsupported, "Voicemail requires a supported Phone database on macOS 26 or later.")
    } catch {
      return .failure(error)
    }
  }

  // The first page is a bounded sample. Do not open recordings or retain sample content.
  static func voicemailSample(_ items: [LocalVoicemail]) -> SourceReadiness {
    guard !items.isEmpty else {
      return SourceReadiness(
        .empty, "No eligible voicemail appeared in this sample. Check for voicemail in Phone.")
    }

    var foundAudio = false
    var foundText = false
    for item in items {
      let audio = item.hasLocalAudioFile
      let text = item.appleText?.contains(where: { !$0.isWhitespace }) == true
      if audio && text {
        return SourceReadiness(
          .ready, "A voicemail in this sample has both a local audio file and an Apple transcript.")
      }
      foundAudio = foundAudio || audio
      foundText = foundText || text
    }

    let detail: String
    switch (foundAudio, foundText) {
    case (true, true):
      detail = "The audio and Apple transcript belong to different voicemails."
    case (true, false):
      detail = "This sample has local audio but no Apple transcript."
    case (false, true):
      detail = "This sample has an Apple transcript but no local audio."
    case (false, false):
      detail = "This sample has neither local audio nor an Apple transcript."
    }
    return SourceReadiness(.limited, detail + " Check the same voicemail in Phone on this Mac.")
  }
}
