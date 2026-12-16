import Foundation

public protocol ImmichSourceReading: Sendable {
  func isConfigured() async -> Bool
  func listImmich(limit: Int) async throws -> [NormalizedSourceRecord]
  func searchImmich(query: String, limit: Int) async throws -> [NormalizedSourceRecord]
  func readImmich(matching keyMatch: MCPRecordKeyMatch) async throws -> NormalizedSourceRecord?
  func loadImmichPreviewData(matching keyMatch: MCPRecordKeyMatch) async throws -> Data
}

public struct DisabledImmichSourceAdapter: ImmichSourceReading {
  public init() {}
  public func isConfigured() async -> Bool { false }
  public func listImmich(limit: Int) async throws -> [NormalizedSourceRecord] { [] }
  public func searchImmich(query: String, limit: Int) async throws -> [NormalizedSourceRecord] {
    []
  }
  public func readImmich(matching keyMatch: MCPRecordKeyMatch) async throws
    -> NormalizedSourceRecord?
  {
    nil
  }
  public func loadImmichPreviewData(matching keyMatch: MCPRecordKeyMatch) async throws -> Data {
    throw MCPErrorPayload.itemUnavailable()
  }
}
