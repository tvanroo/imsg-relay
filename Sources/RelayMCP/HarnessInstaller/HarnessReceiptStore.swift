import Foundation
import RelayCore

/// Atomic disk persistence for `[HarnessID: HarnessInstallReceipt]` at
/// `RelayCorePaths.appSupportDirectory/harness-receipts.json`.
public struct HarnessReceiptStore: Sendable {
  public static var defaultFileURL: URL {
    RelayCorePaths.appSupportDirectory.appendingPathComponent("harness-receipts.json")
  }

  public let fileURL: URL
  private let writer: AtomicConfigWriter

  public init(
    fileURL: URL = HarnessReceiptStore.defaultFileURL,
    writer: AtomicConfigWriter = AtomicConfigWriter()
  ) {
    self.fileURL = fileURL
    self.writer = writer
  }

  public func loadAll() throws -> [HarnessID: HarnessInstallReceipt] {
    let existing = try writer.readExisting(at: fileURL)
    guard let data = existing.data else {
      return [:]
    }
    return try decodeMap(from: data)
  }

  public func receipt(for harness: HarnessID) throws -> HarnessInstallReceipt? {
    try loadAll()[harness]
  }

  public func save(_ receipt: HarnessInstallReceipt) throws {
    if let previous = receipt.previousEntryJSONOrTOML {
      try HarnessLauncher.checkRestorable(previous)
    }
    let existing = try writer.readExisting(at: fileURL)
    var map: [String: HarnessInstallReceipt] =
      if let data = existing.data {
        try decodeRawMap(from: data)
      } else {
        [:]
      }
    map[receipt.harness.rawValue] = receipt
    try writeAtomically(map, expectedPreimageSHA256: existing.sha256)
  }

  public func remove(for harness: HarnessID) throws {
    let existing = try writer.readExisting(at: fileURL)
    guard let data = existing.data else {
      return
    }
    var map = try decodeRawMap(from: data)
    guard map.removeValue(forKey: harness.rawValue) != nil else {
      return
    }
    try writeAtomically(map, expectedPreimageSHA256: existing.sha256)
  }

  private func writeAtomically(
    _ map: [String: HarnessInstallReceipt],
    expectedPreimageSHA256: Data?
  ) throws {
    let encoder = Self.makeEncoder()
    let data = try encoder.encode(map)
    try writer.writeAtomically(
      data,
      to: fileURL,
      expectedPreimageSHA256: expectedPreimageSHA256,
      defaultMode: 0o600
    ) { tempURL in
      let verifyData = try Data(contentsOf: tempURL)
      _ = try Self.makeDecoder().decode([String: HarnessInstallReceipt].self, from: verifyData)
    }
  }

  private func decodeMap(from data: Data) throws -> [HarnessID: HarnessInstallReceipt] {
    let raw = try decodeRawMap(from: data)
    var result: [HarnessID: HarnessInstallReceipt] = [:]
    for (key, value) in raw {
      if let id = HarnessID(rawValue: key) {
        result[id] = value
      }
    }
    return result
  }

  private func decodeRawMap(from data: Data) throws -> [String: HarnessInstallReceipt] {
    try Self.makeDecoder().decode([String: HarnessInstallReceipt].self, from: data)
  }

  private static func makeEncoder() -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    return encoder
  }

  private static func makeDecoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return decoder
  }
}
