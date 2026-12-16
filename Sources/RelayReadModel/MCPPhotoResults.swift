import Foundation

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
