import Foundation
import ImageIO
import RelayReadModel
import Testing

@testable import RelayMCP

enum SourceProbeChecks {
  static let markers: [MCPSource: (search: String, detail: String)] = [
    .messages: ("Coffee", "Coffee tomorrow"),
    .photos: ("Blue Sky", "Blue Sky"),
    .notes: ("Packing List", "Passport, charger, adapter"),
    .voiceMemos: ("Quick Idea", "Remember to water plants"),
    .contacts: ("Ada Lovelace", "ada@example.com"),
    .immich: ("Garden Path", "Garden Path"),
  ]

  // A transient failure, malformed request or disconnected gateway is never a permission check.
  static func denial(_ result: MCPJSONValue, tool: String) throws {
    try #require(result["isError"] == .bool(true))
    #expect(result["structuredContent"] == nil)
    let blocks = try #require(result["content"]?.arrayValue)
    try #require(blocks.count == 1 && blocks[0]["type"] == .string("text"))
    let payload = try MCPJSONValue.parse(try #require(blocks[0]["text"]?.stringValue))
    let code = try #require(payload["code"]?.stringValue)
    let accepted: Set<String> =
      switch tool {
      case "photo_preview": ["SOURCE_DENIED", "PREVIEW_BLOCKED", "ITEM_UNAVAILABLE"]
      case "item_read": ["SOURCE_DENIED", "ITEM_UNAVAILABLE"]
      default: ["SOURCE_DENIED"]
      }
    #expect(accepted.contains(code), "Unexpected denial code for \(tool): \(code)")
    #expect(payload["retryable"] == .bool(false))
    let text = try result.serializedString()
    let disclosed = markers.values.contains { text.contains($0.detail) || text.contains($0.search) }
    #expect(!disclosed, "Denied request included a fixture marker")
  }

  // Check the actual JPEG. Metadata alone could describe the right library over the wrong bytes.
  static func preview(_ result: MCPJSONValue, source: MCPSource) throws {
    let blocks = try #require(result["content"]?.arrayValue)
    let images = blocks.filter { $0["type"] == .string("image") }
    try #require(images.count == 1 && images[0]["mimeType"] == .string("image/jpeg"))
    let encoded = try #require(images[0]["data"]?.stringValue)
    let data = try #require(Data(base64Encoded: encoded))
    try #require(data.starts(with: [0xff, 0xd8]))
    let jpeg = try #require(CGImageSourceCreateWithData(data as CFData, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(jpeg, 0, nil))
    #expect(image.width == (source == .immich ? 24 : 32))
    #expect(image.height == (source == .immich ? 32 : 24))
  }
}
