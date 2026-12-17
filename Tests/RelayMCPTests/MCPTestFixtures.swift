import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import RelayCore
import RelayReadModel
import Testing
import UniformTypeIdentifiers

@testable import RelayMCP

enum MCPTestFixtures {
  static func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("mr-mcp-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  static func makeSyntheticJPEGData(width: Int = 32, height: Int = 24, warm: Bool = false) throws
    -> Data
  {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue
    guard
      let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: bitmapInfo
      )
    else {
      throw NSError(domain: "MCPServerTests", code: 1)
    }
    ctx.setFillColor(red: warm ? 0.8 : 0.2, green: 0.5, blue: warm ? 0.2 : 0.8, alpha: 1.0)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    guard let image = ctx.makeImage() else {
      throw NSError(domain: "MCPServerTests", code: 2)
    }
    let out = NSMutableData()
    guard
      let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)
    else {
      throw NSError(domain: "MCPServerTests", code: 3)
    }
    let exif: [CFString: Any] = [kCGImagePropertyExifUserComment: "Synthetic Camera Location"]
    let gps: [CFString: Any] = [kCGImagePropertyGPSLatitude: 37.7749]
    let props: [CFString: Any] = [
      kCGImagePropertyExifDictionary: exif,
      kCGImagePropertyGPSDictionary: gps,
    ]
    CGImageDestinationAddImage(dest, image, props as CFDictionary)
    guard CGImageDestinationFinalize(dest) else {
      throw NSError(domain: "MCPServerTests", code: 4)
    }
    return out as Data
  }

  static func makeFixtureEnvironment(
    sources: Set<MCPSource> = Set(MCPSource.allCases),
    previewAllowed: Bool = true
  ) throws -> (
    dir: URL,
    policyStore: MCPPolicyStore,
    tcc: StaticTCCAuthorizationChecker,
    service: LiveReadModelService,
    server: MCPServer
  ) {
    let dir = try makeTempDir()
    let policyStore = MCPPolicyStore(fileURL: dir.appendingPathComponent("mcp-policy.json"))
    try policyStore.setLocalSources(sources)
    try policyStore.setPhotoPreviewAllowed(previewAllowed)

    let fixtureDir = dir.appendingPathComponent("fixtures", isDirectory: true)
    try FileManager.default.createDirectory(at: fixtureDir, withIntermediateDirectories: true)

    let baseDate = Date(timeIntervalSince1970: 1_765_740_000)
    let jpegData = try makeSyntheticJPEGData()

    let messages = [
      FixtureMessage(
        rowID: 1,
        chatID: 1,
        chatIdentifier: "+15550100101",
        chatName: "Alice",
        sender: "+15550100101",
        text: "Your verification code is 492817",
        date: baseDate.addingTimeInterval(50)
      ),
      FixtureMessage(
        rowID: 2,
        chatID: 2,
        chatIdentifier: "+15550100102",
        chatName: "Bob",
        sender: "+15550100102",
        text: "Coffee tomorrow at 9am? [ref#12]",
        date: baseDate.addingTimeInterval(40)
      ),
    ]
    let photos = [
      FixturePhoto(
        localIdentifier: "photo-asset-001",
        creationDate: baseDate.addingTimeInterval(30),
        pixelWidth: 32,
        pixelHeight: 24,
        albumNames: ["Trips"],
        title: "Blue Sky",
        caption: "Afternoon walk",
        imageDataBase64: jpegData.base64EncodedString()
      )
    ]
    let contacts = [
      FixtureContact(
        identifier: "contact-001",
        fullName: "Ada Lovelace",
        phones: ["+15550100199"],
        emails: ["ada@example.com"]
      )
    ]
    let notesJSON = """
      [
        {
          "noteID": "note-001",
          "title": "Packing List",
          "folderName": "Travel",
          "snippet": "Passport and charger",
          "bodyText": "Passport, charger, adapter",
          "createdAt": "2026-01-01T00:00:00Z",
          "modifiedAt": "2026-01-01T01:00:00Z"
        }
      ]
      """
    let voiceMemosJSON = """
      [
        {
          "recordingID": "memo-001.m4a",
          "title": "Quick Idea",
          "recordedAt": "2026-01-01T00:30:00Z",
          "durationMs": 4200,
          "transcript": "Remember to water plants"
        }
      ]
      """

    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(messages).write(to: fixtureDir.appendingPathComponent("messages.json"))
    try encoder.encode(photos).write(to: fixtureDir.appendingPathComponent("photos.json"))
    try encoder.encode(contacts).write(to: fixtureDir.appendingPathComponent("contacts.json"))
    try Data(notesJSON.utf8).write(to: fixtureDir.appendingPathComponent("notes.json"))
    try Data(voiceMemosJSON.utf8).write(to: fixtureDir.appendingPathComponent("voice_memos.json"))

    let backend = try FixtureDirectoryLoader.load(from: fixtureDir)
    let tcc = StaticTCCAuthorizationChecker()
    let service = LiveReadModelService(
      policyStore: policyStore,
      tccChecker: tcc,
      tokenCodec: MCPTokenCodec(key: SymmetricKey(size: .bits256)),
      fixtureBackend: backend
    )
    let server = MCPServer(
      service: service,
      policyStore: policyStore,
      caller: .local,
      configuration: MCPServerConfiguration(serverName: "Mac Relay", serverVersion: "0.22.0")
    )
    return (dir, policyStore, tcc, service, server)
  }

  static func callServer(
    _ server: MCPServer,
    request: [String: MCPJSONValue]
  ) async throws -> MCPJSONValue {
    let raw = try MCPJSONValue.object(request).serializedString()
    let responseLine = try #require(await server.handleLine(raw))
    return try MCPJSONValue.parse(responseLine)
  }
}
