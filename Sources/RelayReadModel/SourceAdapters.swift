import AdditionalSourcesCore
import Foundation
import IMsgCore
import IMsgRelayCore
import PhotosRelayCore
import RelayCore
import SQLite

#if os(macOS)
  import UniformTypeIdentifiers
#endif

// MARK: - Shared Message Eligibility & Projection

public enum MessageProjectionHelper {
  public static func isEligible(
    message: Message,
    chatIdentifier: String,
    participants: [String],
    config: RelayConfig,
    filter: RelayMessageFilter = RelayMessageFilter(),
    normalizer: RelayPhoneNormalizer = RelayPhoneNormalizer()
  ) -> Bool {
    let trimmed = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
    if !message.isFromMe {
      if normalizer.isShortCode(message.sender) || normalizer.isShortCode(chatIdentifier) {
        return false
      }
      if RelayMessageFilter.looksLikeOTPMessage(trimmed) {
        return false
      }
    }
    return filter.evaluate(
      message: message,
      chatIdentifier: chatIdentifier,
      participants: participants,
      config: config
    ).isAllowed
  }

  public static func normalize(
    message: Message,
    chatName: String,
    chatIdentifier: String,
    participants: [String],
    contacts: (any ContactDirectoryProviding)? = nil
  ) -> NormalizedSourceRecord {
    let rawHandle = message.sender.isEmpty ? (participants.first ?? chatIdentifier) : message.sender
    let resolvedName: String
    if let contacts, !rawHandle.isEmpty {
      resolvedName = contacts.resolve(handle: rawHandle).displayLabel
    } else {
      resolvedName = rawHandle
    }

    let titleCandidate = !chatName.isEmpty ? chatName : resolvedName
    let title = titleCandidate.isEmpty ? "Message" : titleCandidate
    let participant =
      resolvedName.isEmpty ? (chatIdentifier.isEmpty ? "Unknown" : chatIdentifier) : resolvedName
    let snippetSource =
      message.text.isEmpty
      ? (message.attachmentsCount > 0 ? "[\(message.attachmentsCount) attachment(s)]" : "")
      : message.text

    let direction: MCPMessageDirection = message.isFromMe ? .outbound : .inbound
    let service = MCPMessageService(rawService: message.service)
    let rawKey = "\(message.chatID):\(message.rowID)"

    return NormalizedSourceRecord(
      source: .messages,
      rawRecordKey: rawKey,
      timestamp: message.date,
      title: title,
      snippet: snippetSource,
      hasPreview: false,
      searchableFields: [message.text, participant, rawHandle, chatName],
      payload: .message(
        direction: direction,
        service: service,
        participant: participant,
        text: message.text
      )
    )
  }
}

// MARK: - Live Messages Adapter

public final class MessagesSourceAdapter: MessagesSourceReading, @unchecked Sendable {
  private let storeProvider: @Sendable () throws -> MessageStore
  private let configProvider: @Sendable () -> RelayConfig
  private let contactsDirectory: (any ContactDirectoryProviding)?
  private let filter = RelayMessageFilter()
  private let normalizer = RelayPhoneNormalizer()

  public init(
    storeProvider: @escaping @Sendable () throws -> MessageStore = { try MessageStore() },
    configProvider: @escaping @Sendable () -> RelayConfig = {
      (try? RelayConfigStore().load()) ?? RelayConfig()
    },
    contactsDirectory: (any ContactDirectoryProviding)? = nil
  ) {
    self.storeProvider = storeProvider
    self.configProvider = configProvider
    self.contactsDirectory = contactsDirectory
  }

  public func listEligibleMessages(limitHint: Int) async throws -> [NormalizedSourceRecord] {
    let store = try storeProvider()
    let config = configProvider()
    let target = max(25, limitHint)
    let chats = try store.listChats(limit: 250)

    var collected: [NormalizedSourceRecord] = []
    var seenRowIDs: Set<Int64> = []
    let perChatBatch = max(50, min(target * 2, 200))

    for chat in chats {
      if collected.count >= target {
        let sorted = collected.sorted(by: NormalizedSourceRecord.newestFirstOrder)
        if let cutoff = sorted[target - 1].timestamp, chat.lastMessageAt < cutoff {
          break
        }
      }

      let participants = (try? store.participants(chatID: chat.id)) ?? []
      let msgs = try store.messages(chatID: chat.id, limit: perChatBatch)
      for msg in msgs where seenRowIDs.insert(msg.rowID).inserted {
        guard
          MessageProjectionHelper.isEligible(
            message: msg,
            chatIdentifier: chat.identifier,
            participants: participants,
            config: config,
            filter: filter,
            normalizer: normalizer
          )
        else {
          continue
        }
        collected.append(
          MessageProjectionHelper.normalize(
            message: msg,
            chatName: chat.name,
            chatIdentifier: chat.identifier,
            participants: participants,
            contacts: contactsDirectory
          )
        )
      }
    }

    return collected.sorted(by: NormalizedSourceRecord.newestFirstOrder)
  }

  public func searchEligibleMessages(query: String, limitHint: Int) async throws
    -> [NormalizedSourceRecord]
  {
    let store = try storeProvider()
    let config = configProvider()
    let searchLimit = max(100, limitHint * 4)
    let matched = try store.searchMessages(query: query, match: "substring", limit: searchLimit)

    var chatInfoCache: [Int64: ChatInfo?] = [:]
    var participantsCache: [Int64: [String]] = [:]
    var recordsByRowID: [Int64: NormalizedSourceRecord] = [:]

    func appendIfEligible(_ msg: Message) {
      guard recordsByRowID[msg.rowID] == nil else { return }
      let info: ChatInfo?
      if let cached = chatInfoCache[msg.chatID] {
        info = cached
      } else {
        info = try? store.chatInfo(chatID: msg.chatID)
        chatInfoCache[msg.chatID] = info
      }
      let participants: [String]
      if let cached = participantsCache[msg.chatID] {
        participants = cached
      } else {
        participants = (try? store.participants(chatID: msg.chatID)) ?? []
        participantsCache[msg.chatID] = participants
      }
      let chatIdentifier = info?.identifier ?? ""
      guard
        MessageProjectionHelper.isEligible(
          message: msg,
          chatIdentifier: chatIdentifier,
          participants: participants,
          config: config,
          filter: filter,
          normalizer: normalizer
        )
      else {
        return
      }
      recordsByRowID[msg.rowID] = MessageProjectionHelper.normalize(
        message: msg,
        chatName: info?.name ?? "",
        chatIdentifier: chatIdentifier,
        participants: participants,
        contacts: contactsDirectory
      )
    }

    for msg in matched {
      appendIfEligible(msg)
    }

    // Also include recent eligible messages so queries matching participant/contact names work.
    let recent = try await listEligibleMessages(limitHint: max(50, limitHint * 2))
    let normalizedQuery = query.precomposedStringWithCanonicalMapping
    var combined = Array(recordsByRowID.values).filter { $0.matchesLiteralQuery(normalizedQuery) }
    var existingKeys = Set(combined.map(\.rawRecordKey))
    for item in recent where existingKeys.insert(item.rawRecordKey).inserted {
      if item.matchesLiteralQuery(normalizedQuery) {
        combined.append(item)
      }
    }

    return combined.sorted(by: NormalizedSourceRecord.newestFirstOrder)
  }

  public func readEligibleMessage(matching keyMatch: MCPRecordKeyMatch) async throws
    -> NormalizedSourceRecord?
  {
    let store = try storeProvider()
    let config = configProvider()

    if case .exact(let rawKey) = keyMatch {
      let parts = rawKey.split(separator: ":", maxSplits: 1)
      if parts.count == 2, let chatID = Int64(parts[0]), let rowID = Int64(parts[1]) {
        let page = try store.messagesAfterPage(afterRowID: rowID - 1, chatID: chatID, limit: 5)
        if let msg = page.messages.first(where: { $0.rowID == rowID }) {
          let info = try? store.chatInfo(chatID: chatID)
          let participants = (try? store.participants(chatID: chatID)) ?? []
          guard
            MessageProjectionHelper.isEligible(
              message: msg,
              chatIdentifier: info?.identifier ?? "",
              participants: participants,
              config: config,
              filter: filter,
              normalizer: normalizer
            )
          else {
            return nil
          }
          return MessageProjectionHelper.normalize(
            message: msg,
            chatName: info?.name ?? "",
            chatIdentifier: info?.identifier ?? "",
            participants: participants,
            contacts: contactsDirectory
          )
        }
      }
    }

    let recent = try await listEligibleMessages(limitHint: 250)
    return recent.first { keyMatch.matches($0.rawRecordKey) }
  }
}

// MARK: - Live Photos Adapter

public enum PhotosProjectionHelper {
  private static let rawExtensions: Set<String> = [
    "dng", "cr2", "cr3", "nef", "nrw", "arw", "srf", "sr2", "orf", "raf", "rw2", "raw", "pef",
    "srw", "3fr",
  ]

  public static func classifyMediaType(for asset: PhotosAssetDescriptor) -> MCPPhotoMediaType? {
    switch asset.mediaType.lowercased() {
    case "video":
      return .video
    case "image":
      if isRawAsset(asset) {
        return .raw
      }
      if asset.mediaSubtypes.contains(where: { $0 == "live_photo" || $0 == "live" })
        || asset.resources.contains(where: {
          $0.kind == .pairedLiveVideo || $0.kind == .editedFullSizePairedVideo
        })
      {
        return .live
      }
      return .image
    default:
      return nil
    }
  }

  public static func isRawAsset(_ asset: PhotosAssetDescriptor) -> Bool {
    if asset.mediaSubtypes.contains("raw") { return true }
    let primary = primaryStillResource(for: asset)
    if let primary {
      if isRawResource(primary) { return true }
    }
    return false
  }

  public static func isRawResource(_ resource: PhotosResourceDescriptor) -> Bool {
    let ext = URL(fileURLWithPath: resource.originalFilename).pathExtension.lowercased()
    if rawExtensions.contains(ext) { return true }
    #if os(macOS)
      if let utType = UTType(resource.uti), utType.conforms(to: .rawImage) {
        return true
      }
    #endif
    return resource.uti.lowercased().contains("raw-image")
  }

  public static func primaryStillResource(for asset: PhotosAssetDescriptor)
    -> PhotosResourceDescriptor?
  {
    asset.resources.first(where: { $0.kind == .editedFullSizePhoto && $0.isLocallyAvailable })
      ?? asset.resources.first(where: { $0.kind == .originalPhoto && $0.isLocallyAvailable })
      ?? asset.resources.first(where: { $0.kind == .editedFullSizePhoto })
      ?? asset.resources.first(where: { $0.kind == .originalPhoto })
  }

  public static func normalize(asset: PhotosAssetDescriptor) -> NormalizedSourceRecord? {
    guard !asset.isHidden, !asset.isTrashed,
      let mediaType = classifyMediaType(for: asset)
    else {
      return nil
    }
    let width = max(1, asset.pixelWidth ?? 1)
    let height = max(1, asset.pixelHeight ?? 1)
    let cleanTitle =
      (asset.title?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
        $0.isEmpty ? nil : $0
      }
      ?? (asset.caption?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
        $0.isEmpty ? nil : $0
      }
      ?? primaryStillResource(for: asset)?.originalFilename
      ?? asset.resources.first?.originalFilename
      ?? "Photo"
    let albumSummary = asset.albumNames.filter {
      !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    let peopleSummary = Array(
      Set(
        asset.faceRegions.map { $0.personName.trimmingCharacters(in: .whitespacesAndNewlines) }
          .filter { !$0.isEmpty }
      )
    ).sorted()
    let mlTokens = asset.searchTokens.prefix(12).map { $0 }

    var snippetParts: [String] = []
    if let cap = asset.caption?.trimmingCharacters(in: .whitespacesAndNewlines), !cap.isEmpty {
      snippetParts.append(cap)
    }
    snippetParts.append("\(mediaType.rawValue) (\(width)x\(height))")
    if asset.isFavorite {
      snippetParts.append("favorite")
    }
    if let lat = asset.latitude, let lon = asset.longitude {
      snippetParts.append(String(format: "GPS: %.5f, %.5f", lat, lon))
    }
    if !peopleSummary.isEmpty {
      snippetParts.append("People: \(peopleSummary.joined(separator: ", "))")
    }
    if !albumSummary.isEmpty {
      snippetParts.append("Albums: \(albumSummary.joined(separator: ", "))")
    }
    if !mlTokens.isEmpty {
      snippetParts.append("Tags: \(mlTokens.joined(separator: ", "))")
    }
    let snippet = snippetParts.joined(separator: " • ")

    let stillResource = primaryStillResource(for: asset)
    let isPreviewableStill = (mediaType == .image || mediaType == .live)
    let previewable = isPreviewableStill && (stillResource?.isLocallyAvailable ?? false)

    var searchFields = [cleanTitle, snippet]
    searchFields.append(contentsOf: albumSummary)
    searchFields.append(contentsOf: asset.keywords)
    searchFields.append(contentsOf: peopleSummary)
    searchFields.append(contentsOf: asset.searchTokens)
    if !asset.searchTokens.isEmpty {
      searchFields.append(asset.searchTokens.joined(separator: " "))
    }

    return NormalizedSourceRecord(
      source: .photos,
      rawRecordKey: asset.localIdentifier,
      timestamp: asset.creationDate,
      title: cleanTitle,
      snippet: snippet,
      hasPreview: previewable,
      searchableFields: searchFields,
      payload: .photo(
        mediaType: mediaType,
        width: width,
        height: height,
        albumNames: albumSummary
      )
    )
  }
}

public final class PhotosSourceAdapter: PhotosSourceReading, @unchecked Sendable {
  private let provider: any PhotosLibraryProviding

  public init(provider: any PhotosLibraryProviding) {
    self.provider = provider
  }

  public func listPhotos() async throws -> [NormalizedSourceRecord] {
    let assets = try await fetchRecentAuthorizedAssets(limit: 250)
    return assets.compactMap(PhotosProjectionHelper.normalize(asset:))
      .sorted(by: NormalizedSourceRecord.newestFirstOrder)
  }

  public func searchPhotos(query: String) async throws -> [NormalizedSourceRecord] {
    let auth = await provider.authorizationStatus()
    guard auth.canReadAssets else {
      throw MCPErrorPayload.tccRequired()
    }
    var byID: [String: PhotosAssetDescriptor] = [:]
    let matched = (try? await provider.searchAssets(query: query, limit: 100)) ?? []
    for asset in matched {
      byID[asset.localIdentifier] = asset
    }
    let recent = (try? await provider.fetchRecentAssets(limit: 250)) ?? []
    for asset in recent where byID[asset.localIdentifier] == nil {
      byID[asset.localIdentifier] = asset
    }
    return byID.values.compactMap(PhotosProjectionHelper.normalize(asset:))
      .sorted(by: NormalizedSourceRecord.newestFirstOrder)
  }

  public func readPhoto(matching keyMatch: MCPRecordKeyMatch) async throws
    -> NormalizedSourceRecord?
  {
    guard let matched = try await fetchAuthorizedAsset(matching: keyMatch) else {
      return nil
    }
    return PhotosProjectionHelper.normalize(asset: matched)
  }

  public func loadLocalStillImageData(matching keyMatch: MCPRecordKeyMatch) async throws -> Data {
    guard let asset = try await fetchAuthorizedAsset(matching: keyMatch),
      !asset.isHidden, !asset.isTrashed
    else {
      throw MCPErrorPayload.itemUnavailable()
    }

    guard let mediaType = PhotosProjectionHelper.classifyMediaType(for: asset) else {
      throw MCPErrorPayload.previewBlocked()
    }
    guard mediaType == .image || mediaType == .live else {
      throw MCPErrorPayload.previewBlocked()
    }
    guard let resource = PhotosProjectionHelper.primaryStillResource(for: asset) else {
      throw MCPErrorPayload.itemUnavailable()
    }
    guard !PhotosProjectionHelper.isRawResource(resource) else {
      throw MCPErrorPayload.previewBlocked()
    }

    // Fast path (~40ms): use PhotoKit's locally cached 1024px preview with EXIF date & GPS
    // (never triggers iCloud downloads and avoids exporting/decoding 48MP HEIC originals).
    do {
      if let cachedPreview = try await provider.loadLocalCachedPreviewData(
        forAssetID: asset.localIdentifier,
        maxPixelDimension: PhotoPreviewSanitizer.maxPixelDimension
      ), !cachedPreview.isEmpty {
        return cachedPreview
      }
    } catch PhotosExtractionError.permissionDenied {
      throw MCPErrorPayload.tccRequired()
    } catch {
      // Fall back to exporting the local original resource below.
    }

    if resource.isLocallyAvailable {
      let tempURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("mr-preview-\(UUID().uuidString)")
      defer { try? FileManager.default.removeItem(at: tempURL) }

      do {
        try await provider.exportResource(
          resource,
          forAssetID: asset.localIdentifier,
          to: tempURL,
          allowNetworkAccess: false
        )
        return try Data(contentsOf: tempURL)
      } catch PhotosExtractionError.permissionDenied {
        throw MCPErrorPayload.tccRequired()
      } catch {
        throw MCPErrorPayload.itemUnavailable()
      }
    }

    throw MCPErrorPayload.itemUnavailable()
  }

  private func fetchRecentAuthorizedAssets(limit: Int) async throws -> [PhotosAssetDescriptor] {
    let auth = await provider.authorizationStatus()
    guard auth.canReadAssets else {
      throw MCPErrorPayload.tccRequired()
    }
    do {
      return try await provider.fetchRecentAssets(limit: limit)
    } catch PhotosExtractionError.permissionDenied {
      throw MCPErrorPayload.tccRequired()
    }
  }

  private func fetchAuthorizedAsset(matching keyMatch: MCPRecordKeyMatch) async throws
    -> PhotosAssetDescriptor?
  {
    let auth = await provider.authorizationStatus()
    guard auth.canReadAssets else {
      throw MCPErrorPayload.tccRequired()
    }
    do {
      if case .exact(let rawID) = keyMatch {
        return try await provider.fetchAsset(localIdentifier: rawID)
      }
      let recent = try await provider.fetchRecentAssets(limit: 500)
      if let found = recent.first(where: { keyMatch.matches($0.localIdentifier) }) {
        return found
      }
      let all = try await provider.fetchAssets(albumName: nil)
      return all.first(where: { keyMatch.matches($0.localIdentifier) })
    } catch PhotosExtractionError.permissionDenied {
      throw MCPErrorPayload.tccRequired()
    }
  }
}
