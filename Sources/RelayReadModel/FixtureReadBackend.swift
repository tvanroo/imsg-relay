import AdditionalSourcesCore
import Foundation
import IMsgCore
import IMsgRelayCore
import PhotosRelayCore

public struct FixtureMessage: Codable, Sendable, Equatable {
  public let rowID: Int64
  public let chatID: Int64
  public let chatIdentifier: String
  public let chatName: String
  public let participants: [String]
  public let sender: String
  public let text: String
  public let date: Date
  public let isFromMe: Bool
  public let service: String
  public let attachmentsCount: Int
  public let isReaction: Bool

  public init(
    rowID: Int64,
    chatID: Int64 = 1,
    chatIdentifier: String = "+15550100100",
    chatName: String = "",
    participants: [String] = [],
    sender: String,
    text: String,
    date: Date,
    isFromMe: Bool = false,
    service: String = "iMessage",
    attachmentsCount: Int = 0,
    isReaction: Bool = false
  ) {
    self.rowID = rowID
    self.chatID = chatID
    self.chatIdentifier = chatIdentifier
    self.chatName = chatName
    self.participants = participants.isEmpty ? [sender] : participants
    self.sender = sender
    self.text = text
    self.date = date
    self.isFromMe = isFromMe
    self.service = service
    self.attachmentsCount = attachmentsCount
    self.isReaction = isReaction
  }

  public func toMessage() -> Message {
    Message(
      rowID: rowID,
      chatID: chatID,
      sender: sender,
      text: text,
      date: date,
      isFromMe: isFromMe,
      service: service,
      handleID: nil,
      attachmentsCount: attachmentsCount,
      isReaction: isReaction
    )
  }
}

public struct FixturePhoto: Codable, Sendable, Equatable {
  public let localIdentifier: String
  public let creationDate: Date
  public let mediaType: String
  public let mediaSubtypes: [String]
  public let isHidden: Bool
  public let isTrashed: Bool
  public let pixelWidth: Int
  public let pixelHeight: Int
  public let albumNames: [String]
  public let title: String?
  public let caption: String?
  public let keywords: [String]
  public let resources: [PhotosResourceDescriptor]
  public let localImagePath: String?
  public let imageDataBase64: String?

  public init(
    localIdentifier: String,
    creationDate: Date,
    mediaType: String = "image",
    mediaSubtypes: [String] = [],
    isHidden: Bool = false,
    isTrashed: Bool = false,
    pixelWidth: Int = 1200,
    pixelHeight: Int = 900,
    albumNames: [String] = [],
    title: String? = nil,
    caption: String? = nil,
    keywords: [String] = [],
    resources: [PhotosResourceDescriptor] = [
      PhotosResourceDescriptor(
        kind: .originalPhoto,
        archivedFilename: "original.jpg",
        originalFilename: "IMG_0001.JPG",
        uti: "public.jpeg",
        isLocallyAvailable: true
      )
    ],
    localImagePath: String? = nil,
    imageDataBase64: String? = nil
  ) {
    self.localIdentifier = localIdentifier
    self.creationDate = creationDate
    self.mediaType = mediaType
    self.mediaSubtypes = mediaSubtypes
    self.isHidden = isHidden
    self.isTrashed = isTrashed
    self.pixelWidth = pixelWidth
    self.pixelHeight = pixelHeight
    self.albumNames = albumNames
    self.title = title
    self.caption = caption
    self.keywords = keywords
    self.resources = resources
    self.localImagePath = localImagePath
    self.imageDataBase64 = imageDataBase64
  }

  public func toDescriptor() -> PhotosAssetDescriptor {
    PhotosAssetDescriptor(
      localIdentifier: localIdentifier,
      creationDate: creationDate,
      mediaType: mediaType,
      mediaSubtypes: mediaSubtypes,
      isHidden: isHidden,
      isTrashed: isTrashed,
      pixelWidth: pixelWidth,
      pixelHeight: pixelHeight,
      albumNames: albumNames,
      caption: caption,
      title: title,
      keywords: keywords,
      resources: resources
    )
  }
}

public struct FixtureNote: Codable, Sendable, Equatable {
  public let noteID: String
  public let title: String
  public let folderName: String?
  public let snippet: String
  public let bodyText: String
  public let createdAt: Date
  public let modifiedAt: Date

  public init(
    noteID: String,
    title: String,
    folderName: String? = nil,
    snippet: String,
    bodyText: String,
    createdAt: Date,
    modifiedAt: Date? = nil
  ) {
    self.noteID = noteID
    self.title = title
    self.folderName = folderName
    self.snippet = snippet
    self.bodyText = bodyText
    self.createdAt = createdAt
    self.modifiedAt = modifiedAt ?? createdAt
  }

  public func toNormalizedRecord() -> NormalizedSourceRecord {
    let timestamp = modifiedAt.timeIntervalSince1970 > 0 ? modifiedAt : createdAt
    let cleanTitle =
      title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? "Untitled Note" : title
    let snippetSource =
      snippet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? bodyText : snippet
    let folder = folderName ?? ""
    return NormalizedSourceRecord(
      source: .notes,
      rawRecordKey: noteID,
      timestamp: timestamp,
      title: cleanTitle,
      snippet: snippetSource,
      hasPreview: false,
      searchableFields: [cleanTitle, folder, bodyText],
      payload: .note(text: bodyText, folder: folder)
    )
  }
}

public struct FixtureContact: Codable, Sendable, Equatable {
  public let identifier: String
  public let fullName: String?
  public let givenName: String?
  public let familyName: String?
  public let phones: [String]
  public let emails: [String]

  public init(
    identifier: String,
    fullName: String?,
    givenName: String? = nil,
    familyName: String? = nil,
    phones: [String] = [],
    emails: [String] = []
  ) {
    self.identifier = identifier
    self.fullName = fullName
    self.givenName = givenName
    self.familyName = familyName
    self.phones = phones
    self.emails = emails
  }

  public func toAppleContactRecord() -> AppleContactRecord {
    AppleContactRecord(
      identifier: identifier,
      fullName: fullName,
      givenName: givenName,
      familyName: familyName,
      phones: phones,
      emails: emails
    )
  }
}

public final class InMemoryFixtureReadBackend:
  MessagesSourceReading,
  PhotosSourceReading,
  NotesSourceReading,
  VoiceMemosSourceReading,
  ContactsSourceReading,
  @unchecked Sendable
{
  private let lock = NSLock()
  let scopedReaders: [MCPSource: any MCPScopedSourceReading]
  private var messages: [FixtureMessage]
  private var photos: [FixturePhoto]
  private var photoPayloads: [String: Data]
  private var notes: [FixtureNote]
  private var voiceMemos: [VoiceMemoRecord]
  private var contacts: [AppleContactRecord]
  private var relayConfig: RelayConfig
  private let contactsDirectory: (any ContactDirectoryProviding)?
  private let filter = RelayMessageFilter()
  private let normalizer = RelayPhoneNormalizer()

  public init(
    messages: [FixtureMessage] = [],
    photos: [FixturePhoto] = [],
    photoPayloads: [String: Data] = [:],
    notes: [FixtureNote] = [],
    voiceMemos: [VoiceMemoRecord] = [],
    contacts: [AppleContactRecord] = [],
    relayConfig: RelayConfig = RelayConfig(),
    contactsDirectory: (any ContactDirectoryProviding)? = nil,
    scopedRecords: [FixtureScopedRecord] = []
  ) {
    self.scopedReaders = Dictionary(grouping: scopedRecords, by: \.source)
      .mapValues { ScopedFixtureReader(records: $0) }
    self.messages = messages
    self.photos = photos
    var combinedPayloads = photoPayloads
    for photo in photos where combinedPayloads[photo.localIdentifier] == nil {
      if let b64 = photo.imageDataBase64, let decoded = Data(base64Encoded: b64) {
        combinedPayloads[photo.localIdentifier] = decoded
      }
    }
    self.photoPayloads = combinedPayloads
    self.notes = notes
    self.voiceMemos = voiceMemos
    self.contacts = contacts
    self.relayConfig = relayConfig
    self.contactsDirectory = contactsDirectory
  }

  // MARK: - MessagesSourceReading

  public func listEligibleMessages(limitHint: Int) async throws -> [NormalizedSourceRecord] {
    let (snapshot, config) = lock.withLock { (messages, relayConfig) }
    return snapshot.compactMap { item in
      let msg = item.toMessage()
      guard
        MessageProjectionHelper.isEligible(
          message: msg,
          chatIdentifier: item.chatIdentifier,
          participants: item.participants,
          config: config,
          filter: filter,
          normalizer: normalizer
        )
      else {
        return nil
      }
      return MessageProjectionHelper.normalize(
        message: msg,
        chatName: item.chatName,
        chatIdentifier: item.chatIdentifier,
        participants: item.participants,
        contacts: contactsDirectory
      )
    }
    .sorted(by: NormalizedSourceRecord.newestFirstOrder)
  }

  public func searchEligibleMessages(query: String, limitHint: Int) async throws
    -> [NormalizedSourceRecord]
  {
    let normalizedQuery = query.precomposedStringWithCanonicalMapping
    return try await listEligibleMessages(limitHint: limitHint)
      .filter { $0.matchesLiteralQuery(normalizedQuery) }
  }

  public func readEligibleMessage(matching keyMatch: MCPRecordKeyMatch) async throws
    -> NormalizedSourceRecord?
  {
    let all = try await listEligibleMessages(limitHint: Int.max)
    return all.first { keyMatch.matches($0.rawRecordKey) }
  }

  // MARK: - PhotosSourceReading

  public func listPhotos() async throws -> [NormalizedSourceRecord] {
    let snapshot = lock.withLock { photos }
    return snapshot.compactMap { PhotosProjectionHelper.normalize(asset: $0.toDescriptor()) }
      .sorted(by: NormalizedSourceRecord.newestFirstOrder)
  }

  public func readPhoto(matching keyMatch: MCPRecordKeyMatch) async throws
    -> NormalizedSourceRecord?
  {
    let snapshot = lock.withLock { photos }
    guard let match = snapshot.first(where: { keyMatch.matches($0.localIdentifier) }) else {
      return nil
    }
    return PhotosProjectionHelper.normalize(asset: match.toDescriptor())
  }

  public func loadLocalStillImageData(matching keyMatch: MCPRecordKeyMatch) async throws -> Data {
    let (snapshot, payloads) = lock.withLock { (photos, photoPayloads) }
    guard let match = snapshot.first(where: { keyMatch.matches($0.localIdentifier) }),
      !match.isHidden, !match.isTrashed
    else {
      throw MCPErrorPayload.itemUnavailable()
    }
    let desc = match.toDescriptor()
    guard let mediaType = PhotosProjectionHelper.classifyMediaType(for: desc),
      mediaType == .image || mediaType == .live
    else {
      throw MCPErrorPayload.previewBlocked()
    }
    guard let resource = PhotosProjectionHelper.primaryStillResource(for: desc) else {
      throw MCPErrorPayload.itemUnavailable()
    }
    guard !PhotosProjectionHelper.isRawResource(resource) else {
      throw MCPErrorPayload.previewBlocked()
    }
    guard resource.isLocallyAvailable, let data = payloads[match.localIdentifier] else {
      throw MCPErrorPayload.itemUnavailable()
    }
    return data
  }

  // MARK: - NotesSourceReading

  public func listNotes() async throws -> [NormalizedSourceRecord] {
    let snapshot = lock.withLock { notes }
    return snapshot.map { $0.toNormalizedRecord() }
      .sorted(by: NormalizedSourceRecord.newestFirstOrder)
  }

  public func readNote(matching keyMatch: MCPRecordKeyMatch) async throws -> NormalizedSourceRecord?
  {
    let snapshot = lock.withLock { notes }
    guard let match = snapshot.first(where: { keyMatch.matches($0.noteID) }) else {
      return nil
    }
    return match.toNormalizedRecord()
  }

  // MARK: - VoiceMemosSourceReading

  public func listVoiceMemos() async throws -> [NormalizedSourceRecord] {
    let snapshot = lock.withLock { voiceMemos }
    return snapshot.map(VoiceMemosProjectionHelper.normalize(memo:))
      .sorted(by: NormalizedSourceRecord.newestFirstOrder)
  }

  public func readVoiceMemo(matching keyMatch: MCPRecordKeyMatch) async throws
    -> NormalizedSourceRecord?
  {
    let snapshot = lock.withLock { voiceMemos }
    guard let match = snapshot.first(where: { keyMatch.matches($0.recordingID) }) else {
      return nil
    }
    return VoiceMemosProjectionHelper.normalize(memo: match)
  }

  // MARK: - ContactsSourceReading

  public func listContacts() async throws -> [NormalizedSourceRecord] {
    let snapshot = lock.withLock { contacts }
    return snapshot.map(ContactsProjectionHelper.normalize(record:))
      .sorted(by: NormalizedSourceRecord.newestFirstOrder)
  }

  public func readContact(matching keyMatch: MCPRecordKeyMatch) async throws
    -> NormalizedSourceRecord?
  {
    let snapshot = lock.withLock { contacts }
    guard let match = snapshot.first(where: { keyMatch.matches($0.identifier) }) else {
      return nil
    }
    return ContactsProjectionHelper.normalize(record: match)
  }
}

// MARK: - JSON Fixture Directory Loader (--fixture-dir)

public enum FixtureDirectoryLoader {
  public static func load(from directoryURL: URL) throws -> InMemoryFixtureReadBackend {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601

    let scoped: [FixtureScopedRecord] =
      try loadOptional("scoped.json", in: directoryURL, decoder: decoder) ?? []
    let messages: [FixtureMessage] =
      try loadOptional("messages.json", in: directoryURL, decoder: decoder) ?? []
    let photos: [FixturePhoto] =
      try loadOptional("photos.json", in: directoryURL, decoder: decoder) ?? []
    let notes: [FixtureNote] =
      try loadOptional("notes.json", in: directoryURL, decoder: decoder) ?? []
    let voiceMemos: [VoiceMemoRecord] =
      try loadOptional("voice_memos.json", in: directoryURL, decoder: decoder) ?? []
    let fixtureContacts: [FixtureContact] =
      try loadOptional("contacts.json", in: directoryURL, decoder: decoder) ?? []
    let relayConfig: RelayConfig =
      try loadOptional("relay-config.json", in: directoryURL, decoder: decoder) ?? RelayConfig()

    let basePath = directoryURL.standardizedFileURL.path
    var photoPayloads: [String: Data] = [:]
    for photo in photos {
      if let relPath = photo.localImagePath, !relPath.isEmpty {
        let candidate = directoryURL.appendingPathComponent(relPath).standardizedFileURL
        guard candidate.path.hasPrefix(basePath + "/") else {
          continue
        }
        if let data = try? Data(contentsOf: candidate) {
          photoPayloads[photo.localIdentifier] = data
        }
      }
    }

    return InMemoryFixtureReadBackend(
      messages: messages,
      photos: photos,
      photoPayloads: photoPayloads,
      notes: notes,
      voiceMemos: voiceMemos,
      contacts: fixtureContacts.map { $0.toAppleContactRecord() },
      relayConfig: relayConfig, scopedRecords: scoped
    )
  }

  private static func loadOptional<T: Decodable>(
    _ filename: String,
    in directoryURL: URL,
    decoder: JSONDecoder
  ) throws -> T? {
    let fileURL = directoryURL.appendingPathComponent(filename)
    guard FileManager.default.fileExists(atPath: fileURL.path) else {
      return nil
    }
    let data = try Data(contentsOf: fileURL)
    return try decoder.decode(T.self, from: data)
  }
}
