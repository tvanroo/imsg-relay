import Foundation

public enum MCPMessageDirection: String, Codable, Equatable, Sendable {
  case inbound = "in"
  case outbound = "out"
}

public enum MCPMessageService: String, Codable, Equatable, Sendable {
  case iMessage
  case sms = "SMS"
  case rcs = "RCS"
  case other

  public init(rawService: String) {
    switch rawService.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "imessage":
      self = .iMessage
    case "sms":
      self = .sms
    case "rcs":
      self = .rcs
    default:
      self = .other
    }
  }
}

public enum MCPPhotoMediaType: String, Codable, Equatable, Sendable {
  case image
  case video
  case live
  case raw
}

public struct MCPMessageDetail: Codable, Equatable, Sendable {
  public let source: MCPSource
  public let id: String
  public let when: String?
  public let title: String
  public let snippet: String
  public let hasPreview: Bool
  public let direction: MCPMessageDirection
  public let service: MCPMessageService
  public let participant: String
  public let text: String
  public let truncated: Bool

  public init(
    id: String,
    when: String?,
    title: String,
    snippet: String,
    direction: MCPMessageDirection,
    service: MCPMessageService,
    participant: String,
    text: String,
    truncated: Bool
  ) {
    self.source = .messages
    self.id = id
    self.when = when
    let titleRes = truncateUTF8OrChars(title, maxCharacters: 160)
    let snippetRes = truncateUTF8OrChars(snippet, maxCharacters: 320)
    let participantRes = truncateUTF8OrChars(participant, maxCharacters: 160)
    let textRes = truncateUTF8OrChars(text, maxCharacters: 8192)
    self.title = titleRes.text
    self.snippet = snippetRes.text
    self.hasPreview = false
    self.direction = direction
    self.service = service
    self.participant = participantRes.text
    self.text = textRes.text
    self.truncated =
      truncated || titleRes.truncated || participantRes.truncated || textRes.truncated
  }

  private enum CodingKeys: String, CodingKey {
    case source, id, when, title, snippet, hasPreview, direction, service, participant, text,
      truncated
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(source, forKey: .source)
    try c.encode(id, forKey: .id)
    try c.encode(when, forKey: .when)
    try c.encode(title, forKey: .title)
    try c.encode(snippet, forKey: .snippet)
    try c.encode(hasPreview, forKey: .hasPreview)
    try c.encode(direction, forKey: .direction)
    try c.encode(service, forKey: .service)
    try c.encode(participant, forKey: .participant)
    try c.encode(text, forKey: .text)
    try c.encode(truncated, forKey: .truncated)
  }
}

public struct MCPPhotoDetail: Codable, Equatable, Sendable {
  public let source: MCPSource
  public let id: String
  public let when: String?
  public let title: String
  public let snippet: String
  public let hasPreview: Bool
  public let mediaType: MCPPhotoMediaType
  public let width: Int
  public let height: Int
  public let albumNames: [String]
  public let truncated: Bool

  public init(
    source: MCPSource = .photos,
    id: String,
    when: String?,
    title: String,
    snippet: String,
    hasPreview: Bool,
    mediaType: MCPPhotoMediaType,
    width: Int,
    height: Int,
    albumNames: [String],
    truncated: Bool
  ) {
    self.source = source
    self.id = id
    self.when = when
    let titleRes = truncateUTF8OrChars(title, maxCharacters: 160)
    let snippetRes = truncateUTF8OrChars(snippet, maxCharacters: 320)
    self.title = titleRes.text
    self.snippet = snippetRes.text
    self.hasPreview = hasPreview
    self.mediaType = mediaType
    self.width = max(1, width)
    self.height = max(1, height)

    let nonEmptyAlbums =
      albumNames
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    var albumsTruncated = nonEmptyAlbums.count > 10
    self.albumNames = nonEmptyAlbums.prefix(10).map { album in
      let res = truncateUTF8OrChars(album, maxCharacters: 100)
      if res.truncated { albumsTruncated = true }
      return res.text
    }
    self.truncated = truncated || titleRes.truncated || albumsTruncated
  }

  private enum CodingKeys: String, CodingKey {
    case source, id, when, title, snippet, hasPreview, mediaType, width, height, albumNames,
      truncated
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(source, forKey: .source)
    try c.encode(id, forKey: .id)
    try c.encode(when, forKey: .when)
    try c.encode(title, forKey: .title)
    try c.encode(snippet, forKey: .snippet)
    try c.encode(hasPreview, forKey: .hasPreview)
    try c.encode(mediaType, forKey: .mediaType)
    try c.encode(width, forKey: .width)
    try c.encode(height, forKey: .height)
    try c.encode(albumNames, forKey: .albumNames)
    try c.encode(truncated, forKey: .truncated)
  }
}

public struct MCPNoteDetail: Codable, Equatable, Sendable {
  public let source: MCPSource
  public let id: String
  public let when: String?
  public let title: String
  public let snippet: String
  public let hasPreview: Bool
  public let text: String
  public let folder: String
  public let truncated: Bool

  public init(
    id: String,
    when: String?,
    title: String,
    snippet: String,
    text: String,
    folder: String,
    truncated: Bool
  ) {
    self.source = .notes
    self.id = id
    self.when = when
    let titleRes = truncateUTF8OrChars(title, maxCharacters: 160)
    let snippetRes = truncateUTF8OrChars(snippet, maxCharacters: 320)
    let textRes = truncateUTF8OrChars(text, maxCharacters: 8192)
    let folderRes = truncateUTF8OrChars(folder, maxCharacters: 128)
    self.title = titleRes.text
    self.snippet = snippetRes.text
    self.hasPreview = false
    self.text = textRes.text
    self.folder = folderRes.text
    self.truncated = truncated || titleRes.truncated || textRes.truncated || folderRes.truncated
  }

  private enum CodingKeys: String, CodingKey {
    case source, id, when, title, snippet, hasPreview, text, folder, truncated
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(source, forKey: .source)
    try c.encode(id, forKey: .id)
    try c.encode(when, forKey: .when)
    try c.encode(title, forKey: .title)
    try c.encode(snippet, forKey: .snippet)
    try c.encode(hasPreview, forKey: .hasPreview)
    try c.encode(text, forKey: .text)
    try c.encode(folder, forKey: .folder)
    try c.encode(truncated, forKey: .truncated)
  }
}

public struct MCPVoiceMemoDetail: Codable, Equatable, Sendable {
  public let source: MCPSource
  public let id: String
  public let when: String?
  public let title: String
  public let snippet: String
  public let hasPreview: Bool
  public let durationMs: Int
  public let transcript: String?
  public let truncated: Bool

  public init(
    id: String,
    when: String?,
    title: String,
    snippet: String,
    durationMs: Int,
    transcript: String?,
    truncated: Bool
  ) {
    self.source = .voiceMemos
    self.id = id
    self.when = when
    let titleRes = truncateUTF8OrChars(title, maxCharacters: 160)
    let snippetRes = truncateUTF8OrChars(snippet, maxCharacters: 320)
    self.title = titleRes.text
    self.snippet = snippetRes.text
    self.hasPreview = false
    self.durationMs = max(0, durationMs)
    if let transcript {
      let trRes = truncateUTF8OrChars(transcript, maxCharacters: 8192)
      self.transcript = trRes.text
      self.truncated = truncated || titleRes.truncated || trRes.truncated
    } else {
      self.transcript = nil
      self.truncated = truncated || titleRes.truncated
    }
  }

  private enum CodingKeys: String, CodingKey {
    case source, id, when, title, snippet, hasPreview, durationMs, transcript, truncated
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(source, forKey: .source)
    try c.encode(id, forKey: .id)
    try c.encode(when, forKey: .when)
    try c.encode(title, forKey: .title)
    try c.encode(snippet, forKey: .snippet)
    try c.encode(hasPreview, forKey: .hasPreview)
    try c.encode(durationMs, forKey: .durationMs)
    try c.encode(transcript, forKey: .transcript)
    try c.encode(truncated, forKey: .truncated)
  }
}

public struct MCPContactDetail: Codable, Equatable, Sendable {
  public let source: MCPSource
  public let id: String
  public let when: String?
  public let title: String
  public let snippet: String
  public let hasPreview: Bool
  public let displayName: String
  public let phones: [String]
  public let emails: [String]
  public let truncated: Bool

  public init(
    id: String,
    when: String? = nil,
    title: String,
    snippet: String,
    displayName: String,
    phones: [String],
    emails: [String],
    truncated: Bool
  ) {
    self.source = .contacts
    self.id = id
    self.when = when
    let titleRes = truncateUTF8OrChars(title, maxCharacters: 160)
    let snippetRes = truncateUTF8OrChars(snippet, maxCharacters: 320)
    let nameRes = truncateUTF8OrChars(displayName, maxCharacters: 160)
    self.title = titleRes.text
    self.snippet = snippetRes.text
    self.hasPreview = false
    self.displayName = nameRes.text

    let cleanPhones = phones.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter {
      !$0.isEmpty
    }
    let cleanEmails = emails.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter {
      !$0.isEmpty
    }
    var listTruncated = cleanPhones.count > 5 || cleanEmails.count > 5
    self.phones = cleanPhones.prefix(5).map { phone in
      let res = truncateUTF8OrChars(phone, maxCharacters: 64)
      if res.truncated { listTruncated = true }
      return res.text
    }
    self.emails = cleanEmails.prefix(5).map { email in
      let res = truncateUTF8OrChars(email, maxCharacters: 254)
      if res.truncated { listTruncated = true }
      return res.text
    }
    self.truncated = truncated || titleRes.truncated || nameRes.truncated || listTruncated
  }

  private enum CodingKeys: String, CodingKey {
    case source, id, when, title, snippet, hasPreview, displayName, phones, emails, truncated
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(source, forKey: .source)
    try c.encode(id, forKey: .id)
    try c.encode(when, forKey: .when)
    try c.encode(title, forKey: .title)
    try c.encode(snippet, forKey: .snippet)
    try c.encode(hasPreview, forKey: .hasPreview)
    try c.encode(displayName, forKey: .displayName)
    try c.encode(phones, forKey: .phones)
    try c.encode(emails, forKey: .emails)
    try c.encode(truncated, forKey: .truncated)
  }
}

public enum MCPItemDetail: Codable, Equatable, Sendable {
  case messages(MCPMessageDetail)
  case photos(MCPPhotoDetail)
  case notes(MCPNoteDetail)
  case voiceMemos(MCPVoiceMemoDetail)
  case contacts(MCPContactDetail)
  case immich(MCPPhotoDetail)

  private enum SourceDiscriminatorKey: String, CodingKey {
    case source
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: SourceDiscriminatorKey.self)
    let source = try container.decode(MCPSource.self, forKey: .source)
    switch source {
    case .messages:
      self = .messages(try MCPMessageDetail(from: decoder))
    case .photos:
      self = .photos(try MCPPhotoDetail(from: decoder))
    case .notes:
      self = .notes(try MCPNoteDetail(from: decoder))
    case .voiceMemos:
      self = .voiceMemos(try MCPVoiceMemoDetail(from: decoder))
    case .contacts:
      self = .contacts(try MCPContactDetail(from: decoder))
    case .immich:
      self = .immich(try MCPPhotoDetail(from: decoder))
    }
  }

  public func encode(to encoder: Encoder) throws {
    switch self {
    case .messages(let detail):
      try detail.encode(to: encoder)
    case .photos(let detail):
      try detail.encode(to: encoder)
    case .notes(let detail):
      try detail.encode(to: encoder)
    case .voiceMemos(let detail):
      try detail.encode(to: encoder)
    case .contacts(let detail):
      try detail.encode(to: encoder)
    case .immich(let detail):
      try detail.encode(to: encoder)
    }
  }

  public var source: MCPSource {
    switch self {
    case .messages: return .messages
    case .photos: return .photos
    case .notes: return .notes
    case .voiceMemos: return .voiceMemos
    case .contacts: return .contacts
    case .immich: return .immich
    }
  }

  public var id: String {
    switch self {
    case .messages(let d): return d.id
    case .photos(let d): return d.id
    case .notes(let d): return d.id
    case .voiceMemos(let d): return d.id
    case .contacts(let d): return d.id
    case .immich(let d): return d.id
    }
  }
}

public struct MCPItemReadResponse: Codable, Equatable, Sendable {
  public let item: MCPItemDetail

  public init(item: MCPItemDetail) {
    self.item = item
  }
}

public struct MCPPhotoPreviewMetadata: Codable, Equatable, Sendable {
  public let id: String
  public let mimeType: String
  public let width: Int
  public let height: Int
  public let bytes: Int

  public init(id: String, mimeType: String = "image/jpeg", width: Int, height: Int, bytes: Int) {
    self.id = id
    self.mimeType = mimeType
    self.width = width
    self.height = height
    self.bytes = bytes
  }
}

public struct MCPPhotoPreview: Codable, Equatable, Sendable {
  public let id: String
  public let mimeType: String
  public let width: Int
  public let height: Int
  public let bytes: Int
  public let base64Data: String

  public init(
    id: String,
    mimeType: String = "image/jpeg",
    width: Int,
    height: Int,
    bytes: Int,
    base64Data: String
  ) {
    self.id = id
    self.mimeType = mimeType
    self.width = width
    self.height = height
    self.bytes = bytes
    self.base64Data = base64Data
  }

  public var metadata: MCPPhotoPreviewMetadata {
    MCPPhotoPreviewMetadata(id: id, mimeType: mimeType, width: width, height: height, bytes: bytes)
  }
}

public struct MCPContactSheetTile: Codable, Equatable, Sendable {
  public let index: Int
  public let id: String
  public let when: String?
  public let title: String
  public let snippet: String

  public init(index: Int, id: String, when: String?, title: String, snippet: String) {
    self.index = index
    self.id = id
    self.when = when
    self.title = truncateUTF8OrChars(title, maxCharacters: 160).text
    self.snippet = truncateUTF8OrChars(snippet, maxCharacters: 320).text
  }

  private enum CodingKeys: String, CodingKey {
    case index, id, when, title, snippet
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(index, forKey: .index)
    try c.encode(id, forKey: .id)
    if let when {
      try c.encode(when, forKey: .when)
    } else {
      try c.encodeNil(forKey: .when)
    }
    try c.encode(title, forKey: .title)
    try c.encode(snippet, forKey: .snippet)
  }
}

public struct MCPPhotoContactSheetMetadata: Codable, Equatable, Sendable {
  public let mimeType: String
  public let width: Int
  public let height: Int
  public let bytes: Int
  public let tiles: [MCPContactSheetTile]

  public init(
    mimeType: String = "image/jpeg",
    width: Int,
    height: Int,
    bytes: Int,
    tiles: [MCPContactSheetTile]
  ) {
    self.mimeType = mimeType
    self.width = width
    self.height = height
    self.bytes = bytes
    self.tiles = tiles
  }
}

public struct MCPPhotoContactSheet: Codable, Equatable, Sendable {
  public let mimeType: String
  public let width: Int
  public let height: Int
  public let bytes: Int
  public let tiles: [MCPContactSheetTile]
  public let base64Data: String

  public init(
    mimeType: String = "image/jpeg",
    width: Int,
    height: Int,
    bytes: Int,
    tiles: [MCPContactSheetTile],
    base64Data: String
  ) {
    self.mimeType = mimeType
    self.width = width
    self.height = height
    self.bytes = bytes
    self.tiles = tiles
    self.base64Data = base64Data
  }

  public var metadata: MCPPhotoContactSheetMetadata {
    MCPPhotoContactSheetMetadata(
      mimeType: mimeType,
      width: width,
      height: height,
      bytes: bytes,
      tiles: tiles
    )
  }
}
