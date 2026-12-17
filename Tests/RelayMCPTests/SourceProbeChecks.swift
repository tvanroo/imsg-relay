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
      case "photo_preview", "photos_contact_sheet":
        ["SOURCE_DENIED", "PREVIEW_BLOCKED", "ITEM_UNAVAILABLE"]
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
  private static func jpeg(_ result: MCPJSONValue) throws -> CGImage {
    let blocks = try #require(result["content"]?.arrayValue)
    let images = blocks.filter { $0["type"] == .string("image") }
    try #require(images.count == 1 && images[0]["mimeType"] == .string("image/jpeg"))
    let encoded = try #require(images[0]["data"]?.stringValue)
    let data = try #require(Data(base64Encoded: encoded))
    try #require(data.starts(with: [0xff, 0xd8]))
    let jpeg = try #require(CGImageSourceCreateWithData(data as CFData, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(jpeg, 0, nil))
    let metadata = try #require(result["structuredContent"])
    #expect(metadata["width"] == .int(Int64(image.width)))
    #expect(metadata["height"] == .int(Int64(image.height)))
    #expect(metadata["bytes"] == .int(Int64(data.count)))
    return image
  }

  static func preview(_ result: MCPJSONValue, source: MCPSource) throws {
    let image = try jpeg(result)
    #expect(image.width == (source == .immich ? 24 : 32))
    #expect(image.height == (source == .immich ? 32 : 24))
  }

  static func contactSheet(_ result: MCPJSONValue, source: MCPSource, id: String?) throws {
    let tiles = try #require(result["structuredContent"]?["tiles"]?.arrayValue)
    try #require(tiles.count == 1)
    #expect(tiles[0]["index"] == .int(1))
    let tileID = try #require(tiles[0]["id"]?.stringValue)
    #expect(!tileID.isEmpty)
    if let id { #expect(tileID == id) }
    let marker = try #require(markers[source])
    #expect(tiles[0]["title"] == .string(marker.search))

    // The square crop removes aspect ratio as a way to distinguish libraries.
    // Sample the center, clear of the border and numbered badge.
    let image = try jpeg(result)
    let sample = try #require(
      image.cropping(
        to: CGRect(
          x: image.width / 2, y: image.height / 2, width: 1, height: 1)))
    let pixel = try #require(
      CGContext(
        data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue))
    pixel.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    let rgb = try #require(pixel.data).assumingMemoryBound(to: UInt8.self)
    let contrast = Int(rgb[0]) - Int(rgb[2])
    #expect(source == .immich ? contrast > 80 : contrast < -80)
  }
}
