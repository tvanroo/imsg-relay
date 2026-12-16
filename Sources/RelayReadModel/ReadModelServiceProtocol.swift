import Foundation

public protocol ReadModelServiceProtocol: Sendable {
  func makeReturnCheck(caller: MCPCallerKind) -> @Sendable () async throws -> Void
  func listSources(caller: MCPCallerKind) async throws -> [MCPApprovedSourceEntry]
  func listItems(
    source: MCPSource,
    limit: Int,
    cursor: String?,
    caller: MCPCallerKind
  ) async throws -> MCPItemsPage
  func searchItems(
    source: MCPSource,
    query: String,
    limit: Int,
    cursor: String?,
    caller: MCPCallerKind
  ) async throws -> MCPItemsPage
  func readItem(
    source: MCPSource,
    id: String,
    caller: MCPCallerKind
  ) async throws -> MCPItemDetail
  func previewPhoto(
    id: String,
    caller: MCPCallerKind
  ) async throws -> MCPPhotoPreview
  func previewPhoto(
    source: MCPSource,
    id: String,
    caller: MCPCallerKind
  ) async throws -> MCPPhotoPreview
  func contactSheetPhotos(
    source: MCPSource,
    ids: [String]?,
    limit: Int,
    caller: MCPCallerKind
  ) async throws -> MCPPhotoContactSheet
}

extension ReadModelServiceProtocol {
  public func makeReturnCheck(caller: MCPCallerKind) -> @Sendable () async throws -> Void { {} }

  public func previewPhoto(
    source: MCPSource,
    id: String,
    caller: MCPCallerKind
  ) async throws -> MCPPhotoPreview {
    try await previewPhoto(id: id, caller: caller)
  }

  public func contactSheetPhotos(
    source: MCPSource = .photos,
    ids: [String]?,
    limit: Int,
    caller: MCPCallerKind
  ) async throws -> MCPPhotoContactSheet {
    throw MCPErrorPayload.itemUnavailable()
  }
}
