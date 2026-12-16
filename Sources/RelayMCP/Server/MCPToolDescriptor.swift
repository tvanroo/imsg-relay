import Foundation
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

public enum MCPToolValidationError: Error, Equatable, Sendable {
  case unknownTool(String)
  case invalidArguments(String)
  case invalidOutput(String)
}
