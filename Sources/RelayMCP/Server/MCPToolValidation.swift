import Foundation
import RelayReadModel

extension MCPToolCatalog {
  public static func validateArguments(
    _ arguments: MCPJSONValue?,
    for toolName: String, revision: MCPCatalogRevision = .legacy
  ) throws -> MCPValidatedToolArguments {
    try MCPToolValidator.validateArguments(arguments, for: toolName, revision: revision)
  }

  public static func validateOutput(
    _ output: MCPJSONValue, for tool: MCPToolName, revision: MCPCatalogRevision = .legacy
  ) throws {
    try MCPToolValidator.validateOutput(output, for: tool, revision: revision)
  }
}

enum MCPToolValidator {
  /// The reader may skip unavailable thumbnails. It must never fill a gap
  /// with an image outside the requested prefix or reuse a single selection.
  static func matchesSheet(_ tiles: [MCPContactSheetTile], ids: [String]?, limit: Int) -> Bool {
    guard (1...9).contains(limit), !tiles.isEmpty, tiles.count <= limit else { return false }
    var remaining = (ids ?? []).prefix(limit)
    var recent = Set<String>()
    for (offset, tile) in tiles.enumerated() {
      guard tile.index == offset + 1 else { return false }
      if ids != nil {
        guard let position = remaining.firstIndex(of: tile.id) else { return false }
        remaining = remaining.suffix(from: position + 1)
      } else if !recent.insert(tile.id).inserted {
        return false
      }
    }
    return true
  }

  static func validateArguments(
    _ arguments: MCPJSONValue?,
    for rawName: String, revision: MCPCatalogRevision
  ) throws -> MCPValidatedToolArguments {
    guard let toolName = MCPToolName(rawValue: rawName) else {
      throw MCPToolValidationError.unknownTool(rawName)
    }

    let dict: [String: MCPJSONValue]
    if let arguments {
      guard let object = arguments.objectValue else {
        throw MCPToolValidationError.invalidArguments("arguments must be an object")
      }
      dict = object
    } else {
      dict = [:]
    }

    switch toolName {
    case .sourcesList:
      guard dict.isEmpty else {
        throw MCPToolValidationError.invalidArguments("unexpected arguments for sources_list")
      }
      return .sourcesList

    case .itemsList:
      try rejectUnexpectedKeys(in: dict, allowed: ["source", "limit", "cursor"])
      let source = try requireSource(in: dict, revision: revision)
      let limit = try optionalLimit(in: dict)
      let cursor = try optionalCursor(in: dict)
      return .itemsList(source: source, limit: limit, cursor: cursor)

    case .itemsSearch:
      try rejectUnexpectedKeys(in: dict, allowed: ["source", "query", "limit", "cursor"])
      let source = try requireSource(in: dict, revision: revision)
      let query = try requireNonBlankQuery(in: dict)
      let limit = try optionalLimit(in: dict)
      let cursor = try optionalCursor(in: dict)
      return .itemsSearch(source: source, query: query, limit: limit, cursor: cursor)

    case .itemRead:
      try rejectUnexpectedKeys(in: dict, allowed: ["source", "id"])
      let source = try requireSource(in: dict, revision: revision)
      let id = try requireID(in: dict)
      return .itemRead(source: source, id: id)

    case .photoPreview:
      try rejectUnexpectedKeys(in: dict, allowed: ["source", "id"])
      let source = try requireSource(in: dict, revision: revision)
      guard source == .photos || source == .immich else {
        throw MCPToolValidationError.invalidArguments(
          "photo_preview requires source=photos or source=immich")
      }
      let id = try requireID(in: dict)
      return .photoPreview(source: source, id: id)

    case .photosContactSheet:
      try rejectUnexpectedKeys(in: dict, allowed: ["source", "ids", "limit"])
      let source = try requireSource(in: dict, revision: revision)
      guard source == .photos || source == .immich else {
        throw MCPToolValidationError.invalidArguments(
          "photos_contact_sheet requires source=photos or source=immich")
      }
      var parsedIDs: [String]? = nil
      if let idsVal = dict["ids"] {
        guard let arr = idsVal.arrayValue, (1...9).contains(arr.count) else {
          throw MCPToolValidationError.invalidArguments("ids must be an array of 1..9 item IDs")
        }
        var out: [String] = []
        for elem in arr {
          guard let raw = elem.stringValue, isValidToken(raw, min: 22, max: 160) else {
            throw MCPToolValidationError.invalidArguments("invalid photo item id in ids")
          }
          out.append(raw)
        }
        parsedIDs = out
      }
      var limit = 9
      if let limitVal = dict["limit"] {
        guard let n = limitVal.intValue, (1...9).contains(n) else {
          throw MCPToolValidationError.invalidArguments("limit must be an integer 1..9")
        }
        limit = Int(n)
      }
      return .photosContactSheet(source: source, ids: parsedIDs, limit: limit)
    }
  }

  static func validateOutput(
    _ output: MCPJSONValue, for tool: MCPToolName, revision: MCPCatalogRevision
  ) throws {
    guard var dict = output.objectValue else {
      throw MCPToolValidationError.invalidOutput("output must be an object")
    }
    if let field = dict.removeValue(forKey: "dataNotice") {
      guard tool != .sourcesList, let value = field.stringValue,
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, value.utf8.count <= 250,
        value.rangeOfCharacter(from: CharacterSet.controlCharacters.union(.newlines)) == nil
      else { throw MCPToolValidationError.invalidOutput("invalid source notice") }
    }
    switch tool {
    case .sourcesList:
      try requireExactKeys(dict, keys: ["sources"])
      guard let sources = dict["sources"]?.arrayValue, sources.count <= revision.sources.count
      else {
        throw MCPToolValidationError.invalidOutput("invalid sources array")
      }
      var seen = Set<MCPSource>()
      for entry in sources {
        guard let obj = entry.objectValue else {
          throw MCPToolValidationError.invalidOutput("source entry must be an object")
        }
        let src = try requireSource(in: obj, revision: revision)
        if src.isExpanded {
          try requireExactKeys(obj, keys: ["source", "canPreview", "canReadContent"])
          guard obj["canReadContent"]?.boolValue != nil, obj["canPreview"] == .bool(false) else {
            throw MCPToolValidationError.invalidOutput("invalid expanded source flags")
          }
        } else {
          try requireExactKeys(obj, keys: ["source", "canPreview"])
        }
        guard seen.insert(src).inserted else {
          throw MCPToolValidationError.invalidOutput("duplicate source entry")
        }
        guard obj["canPreview"]?.boolValue != nil else {
          throw MCPToolValidationError.invalidOutput("canPreview must be boolean")
        }
      }

    case .itemsList, .itemsSearch:
      try requireExactKeys(dict, keys: ["items", "nextCursor"])
      guard let items = dict["items"]?.arrayValue, items.count <= 25 else {
        throw MCPToolValidationError.invalidOutput("invalid items array")
      }
      for item in items {
        guard let itemObj = item.objectValue else {
          throw MCPToolValidationError.invalidOutput("summary item must be an object")
        }
        try validateSummaryFields(
          itemObj, revision: revision,
          exactKeys: ["source", "id", "when", "title", "snippet", "hasPreview"]
        )
      }
      guard let nextCursor = dict["nextCursor"] else {
        throw MCPToolValidationError.invalidOutput("missing nextCursor")
      }
      if !nextCursor.isNull {
        guard let token = nextCursor.stringValue, isValidToken(token, min: 16, max: 512) else {
          throw MCPToolValidationError.invalidOutput("invalid nextCursor")
        }
      }

    case .itemRead:
      try requireExactKeys(dict, keys: ["item"])
      guard let itemObj = dict["item"]?.objectValue else {
        throw MCPToolValidationError.invalidOutput("item must be an object")
      }
      let source = try requireSource(in: itemObj, revision: revision)
      try validateItemDetail(itemObj, source: source)

    case .photoPreview:
      try requireExactKeys(dict, keys: ["id", "mimeType", "width", "height", "bytes"])
      guard let id = dict["id"]?.stringValue, isValidToken(id, min: 22, max: 160),
        dict["mimeType"]?.stringValue == "image/jpeg",
        let width = dict["width"]?.intValue, (1...1024).contains(width),
        let height = dict["height"]?.intValue, (1...1024).contains(height),
        let bytes = dict["bytes"]?.intValue, (1...500_000).contains(bytes)
      else {
        throw MCPToolValidationError.invalidOutput("invalid photo preview metadata")
      }

    case .photosContactSheet:
      try requireExactKeys(dict, keys: ["mimeType", "width", "height", "bytes", "tiles"])
      guard dict["mimeType"]?.stringValue == "image/jpeg",
        let width = dict["width"]?.intValue, (1...1024).contains(width),
        let height = dict["height"]?.intValue, (1...1024).contains(height),
        let bytes = dict["bytes"]?.intValue, (1...500_000).contains(bytes),
        let tiles = dict["tiles"]?.arrayValue, (1...9).contains(tiles.count)
      else {
        throw MCPToolValidationError.invalidOutput("invalid contact sheet metadata")
      }
      for tile in tiles {
        guard let tObj = tile.objectValue else {
          throw MCPToolValidationError.invalidOutput("tile must be an object")
        }
        try requireExactKeys(tObj, keys: ["index", "id", "when", "title", "snippet"])
        guard let idx = tObj["index"]?.intValue, (1...9).contains(idx),
          let id = tObj["id"]?.stringValue, isValidToken(id, min: 22, max: 160),
          let when = tObj["when"], isValidWhen(when),
          let title = tObj["title"]?.stringValue, title.count <= 160,
          let snippet = tObj["snippet"]?.stringValue, snippet.count <= 320
        else {
          throw MCPToolValidationError.invalidOutput("invalid contact sheet tile")
        }
      }
    }
  }

}

extension MCPToolValidator {
  private static func validateSummaryFields(
    _ obj: [String: MCPJSONValue], revision: MCPCatalogRevision = .legacy, exactKeys: Set<String>?
  )
    throws
  {
    if let exactKeys {
      try requireExactKeys(obj, keys: exactKeys)
    }
    let source = try requireSource(in: obj, revision: revision)
    guard let id = obj["id"]?.stringValue, isValidToken(id, min: 22, max: 160),
      let when = obj["when"], isValidWhen(when),
      let title = obj["title"]?.stringValue, title.count <= 160,
      let snippet = obj["snippet"]?.stringValue, snippet.count <= 320,
      let preview = obj["hasPreview"]?.boolValue, !source.isExpanded || !preview
    else {
      throw MCPToolValidationError.invalidOutput("invalid summary item fields")
    }
  }

  private static func validateItemDetail(_ obj: [String: MCPJSONValue], source: MCPSource) throws {
    switch source {
    case .safari, .callHistory, .whatsapp, .mail, .podcasts, .books, .folders:
      guard let fields = MCPExpandedField.fields(for: source) else {
        throw MCPToolValidationError.invalidOutput("missing detail schema")
      }
      try requireExactKeys(
        obj, keys: Set(fields.keys).union(["source", "id", "title", "when", "truncated"]))
      guard let id = obj["id"]?.stringValue, isValidToken(id, min: 22, max: 160),
        let title = obj["title"]?.stringValue, title.unicodeScalars.count <= 160,
        let when = obj["when"], isValidWhen(when), obj["truncated"]?.boolValue != nil,
        fields.allSatisfy({ field in obj[field.key].map(field.value.permits) == true })
      else {
        throw MCPToolValidationError.invalidOutput("invalid expanded detail")
      }

    case .messages:
      let keys: Set<String> = [
        "source", "id", "when", "title", "snippet", "hasPreview",
        "direction", "service", "participant", "text", "truncated",
      ]
      try requireExactKeys(obj, keys: keys)
      try validateSummaryFields(obj, exactKeys: nil)
      guard let dir = obj["direction"]?.stringValue, dir == "in" || dir == "out",
        let svc = obj["service"]?.stringValue, ["iMessage", "SMS", "RCS", "other"].contains(svc),
        let participant = obj["participant"]?.stringValue, participant.count <= 160,
        let text = obj["text"]?.stringValue, text.count <= 8192,
        obj["truncated"]?.boolValue != nil
      else {
        throw MCPToolValidationError.invalidOutput("invalid message detail")
      }

    case .photos, .immich:
      let keys: Set<String> = [
        "source", "id", "when", "title", "snippet", "hasPreview",
        "mediaType", "width", "height", "albumNames", "truncated",
      ]
      try requireExactKeys(obj, keys: keys)
      try validateSummaryFields(obj, exactKeys: nil)
      guard let mediaType = obj["mediaType"]?.stringValue,
        ["image", "video", "live", "raw"].contains(mediaType),
        let width = obj["width"]?.intValue, (1...MCPToolCatalog.maxIntegerValue).contains(width),
        let height = obj["height"]?.intValue, (1...MCPToolCatalog.maxIntegerValue).contains(height),
        let albums = obj["albumNames"]?.arrayValue, albums.count <= 10,
        albums.allSatisfy({
          ($0.stringValue?.count ?? 0) >= 1 && ($0.stringValue?.count ?? 101) <= 100
        }),
        obj["truncated"]?.boolValue != nil
      else {
        throw MCPToolValidationError.invalidOutput("invalid photo detail")
      }

    case .notes:
      let keys: Set<String> = [
        "source", "id", "when", "title", "snippet", "hasPreview", "text", "folder", "truncated",
      ]
      try requireExactKeys(obj, keys: keys)
      try validateSummaryFields(obj, exactKeys: nil)
      guard let text = obj["text"]?.stringValue, text.count <= 8192,
        let folder = obj["folder"]?.stringValue, folder.count <= 128,
        obj["truncated"]?.boolValue != nil
      else {
        throw MCPToolValidationError.invalidOutput("invalid note detail")
      }

    case .voiceMemos:
      let keys: Set<String> = [
        "source", "id", "when", "title", "snippet", "hasPreview", "durationMs", "transcript",
        "truncated",
      ]
      try requireExactKeys(obj, keys: keys)
      try validateSummaryFields(obj, exactKeys: nil)
      guard let durationMs = obj["durationMs"]?.intValue,
        (0...MCPToolCatalog.maxIntegerValue).contains(durationMs),
        let transcript = obj["transcript"],
        transcript.isNull || (transcript.stringValue.map { $0.count <= 8192 } ?? false),
        obj["truncated"]?.boolValue != nil
      else {
        throw MCPToolValidationError.invalidOutput("invalid voice memo detail")
      }

    case .contacts:
      let keys: Set<String> = [
        "source", "id", "when", "title", "snippet", "hasPreview",
        "displayName", "phones", "emails", "truncated",
      ]
      try requireExactKeys(obj, keys: keys)
      try validateSummaryFields(obj, exactKeys: nil)
      guard let displayName = obj["displayName"]?.stringValue, displayName.count <= 160,
        let phones = obj["phones"]?.arrayValue, phones.count <= 5,
        phones.allSatisfy({
          ($0.stringValue?.count ?? 0) >= 1 && ($0.stringValue?.count ?? 65) <= 64
        }),
        let emails = obj["emails"]?.arrayValue, emails.count <= 5,
        emails.allSatisfy({
          ($0.stringValue?.count ?? 0) >= 1 && ($0.stringValue?.count ?? 255) <= 254
        }),
        obj["truncated"]?.boolValue != nil
      else {
        throw MCPToolValidationError.invalidOutput("invalid contact detail")
      }
    }
  }

  private static func rejectUnexpectedKeys(in dict: [String: MCPJSONValue], allowed: Set<String>)
    throws
  {
    for key in dict.keys where !allowed.contains(key) {
      throw MCPToolValidationError.invalidArguments("unexpected field")
    }
  }

  private static func requireExactKeys(_ dict: [String: MCPJSONValue], keys: Set<String>) throws {
    guard Set(dict.keys) == keys else {
      throw MCPToolValidationError.invalidOutput("object keys do not match schema")
    }
  }

  private static func requireSource(in dict: [String: MCPJSONValue], revision: MCPCatalogRevision)
    throws -> MCPSource
  {
    guard let raw = dict["source"]?.stringValue, let source = MCPSource(rawValue: raw),
      revision.sources.contains(source)
    else {
      throw MCPToolValidationError.invalidArguments("invalid or missing source")
    }
    return source
  }

  private static func optionalLimit(in dict: [String: MCPJSONValue]) throws -> Int {
    guard let rawLimit = dict["limit"] else {
      return MCPToolCatalog.defaultLimit
    }
    guard let intValue = rawLimit.intValue, intValue >= 1,
      intValue <= Int64(MCPToolCatalog.maxLimit)
    else {
      throw MCPToolValidationError.invalidArguments("limit must be integer in 1...25")
    }
    return Int(intValue)
  }

  private static func optionalCursor(in dict: [String: MCPJSONValue]) throws -> String? {
    guard let rawCursor = dict["cursor"] else {
      return nil
    }
    guard let token = rawCursor.stringValue, isValidToken(token, min: 16, max: 512) else {
      throw MCPToolValidationError.invalidArguments("invalid cursor")
    }
    return token
  }

  private static func requireNonBlankQuery(in dict: [String: MCPJSONValue]) throws -> String {
    guard let query = dict["query"]?.stringValue,
      query.count >= 1,
      query.unicodeScalars.count <= 160,
      query.unicodeScalars.contains(where: { !CharacterSet.whitespacesAndNewlines.contains($0) })
    else {
      throw MCPToolValidationError.invalidArguments("invalid query")
    }
    return query
  }

  private static func requireID(in dict: [String: MCPJSONValue]) throws -> String {
    guard let id = dict["id"]?.stringValue, isValidToken(id, min: 22, max: 160) else {
      throw MCPToolValidationError.invalidArguments("invalid id")
    }
    return id
  }

  private static func isValidWhen(_ value: MCPJSONValue) -> Bool {
    if value.isNull { return true }
    guard let text = value.stringValue, text.hasSuffix("Z") else { return false }
    return MCPDateFormatting.parseISO8601(text) != nil
  }

  private static func isValidToken(_ value: String, min: Int, max: Int) -> Bool {
    guard value.count >= min, value.count <= max else { return false }
    for scalar in value.unicodeScalars {
      let val = scalar.value
      let isAlphaNum =
        (val >= 65 && val <= 90) || (val >= 97 && val <= 122) || (val >= 48 && val <= 57)
      if !(isAlphaNum || val == 45 || val == 95) {
        return false
      }
    }
    return true
  }
}
