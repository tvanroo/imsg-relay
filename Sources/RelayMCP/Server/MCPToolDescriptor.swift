import Foundation
import RelayCore
import RelayReadModel

public enum MCPToolName: String, CaseIterable, Codable, Sendable {
  case sourcesList = "sources_list"
  case itemsList = "items_list"
  case itemsSearch = "items_search"
  case itemRead = "item_read"
  case photoPreview = "photo_preview"
  case photosContactSheet = "photos_contact_sheet"
}

public struct MCPToolDescriptor: Sendable, Equatable {
  public let name: MCPToolName
  public let description: String
  public let inputSchema: MCPJSONValue
  public let outputSchema: MCPJSONValue
  public let annotations: MCPJSONValue

  public func toJSONValue() -> MCPJSONValue {
    .object([
      "name": .string(name.rawValue),
      "description": .string(description),
      "inputSchema": inputSchema,
      "outputSchema": outputSchema,
      "annotations": annotations,
    ])
  }
}

public enum MCPValidatedToolArguments: Sendable, Equatable {
  case sourcesList
  case itemsList(source: MCPSource, limit: Int, cursor: String?)
  case itemsSearch(source: MCPSource, query: String, limit: Int, cursor: String?)
  case itemRead(source: MCPSource, id: String)
  case photoPreview(source: MCPSource, id: String)
  case photosContactSheet(source: MCPSource, ids: [String]?, limit: Int)
}

// Only the validated request chooses the source. Never derive the warning
// from an item's name, sender, title, snippet, route label or role.
enum MCPDataNotice {
  static let schema = MCPJSONValue.object([
    "type": .string("string"), "minLength": .int(1), "maxLength": .int(250),
    "description": .string("Source warning from the Mac, up to 250 UTF-8 bytes."),
  ])

  static func wrap(_ output: MCPJSONValue) -> MCPJSONValue {
    guard var schema = output.objectValue, var fields = schema["properties"]?.objectValue else {
      preconditionFailure("Expected closed object schema")
    }
    fields["dataNotice"] = Self.schema
    schema["properties"] = .object(fields)
    return .object(schema)
  }

  static func adding(_ sourceID: String, to value: MCPJSONValue) -> MCPJSONValue {
    guard var fields = value.objectValue, let warning = SourceNotice.text(for: sourceID) else {
      return value
    }
    fields["dataNotice"] = .string(warning)
    return .object(fields)
  }
}

public enum MCPToolValidationError: Error, Equatable, Sendable {
  case unknownTool(String)
  case invalidArguments(String)
  case invalidOutput(String)
}
