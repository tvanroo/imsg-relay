import Foundation
import RelayReadModel

private struct MCPTimeoutError: Error {}

extension MCPServer {
  func handleToolsCall(
    id: MCPJSONValue,
    params: [String: MCPJSONValue],
    protocolVersion: MCPProtocolVersion
  ) async -> MCPJSONValue? {
    guard Set(params.keys).isSubset(of: ["name", "arguments", "_meta"]),
      let rawName = params["name"]?.stringValue
    else {
      return makeErrorEnvelope(id: id, code: -32602, message: "Invalid params")
    }

    let validatedArgs: MCPValidatedToolArguments
    do {
      validatedArgs = try MCPToolCatalog.validateArguments(params["arguments"], for: rawName)
    } catch {
      return makeErrorEnvelope(id: id, code: -32602, message: "Invalid params")
    }

    policyReloadHandler?()
    let caller = callerProvider()

    do {
      return try await executeWithTimeout(timeout: configuration.requestTimeout) {
        try await self.runValidatedToolCall(
          id: id,
          args: validatedArgs,
          caller: caller,
          protocolVersion: protocolVersion
        )
      }
    } catch let mcpError as MCPErrorPayload {
      return makeToolErrorEnvelope(id: id, payload: mcpError, protocolVersion: protocolVersion)
    } catch is MCPTimeoutError {
      return makeToolErrorEnvelope(
        id: id,
        payload: .serviceUnavailable(retryAfterSeconds: 5),
        protocolVersion: protocolVersion
      )
    } catch is CancellationError {
      if Task.isCancelled { return nil }
      return makeToolErrorEnvelope(
        id: id,
        payload: .serviceUnavailable(retryAfterSeconds: 5),
        protocolVersion: protocolVersion
      )
    } catch {
      return makeToolErrorEnvelope(
        id: id,
        payload: .serviceUnavailable(),
        protocolVersion: protocolVersion
      )
    }
  }

  private func runValidatedToolCall(
    id: MCPJSONValue,
    args: MCPValidatedToolArguments,
    caller: MCPCallerKind,
    protocolVersion: MCPProtocolVersion
  ) async throws -> MCPJSONValue {
    switch args {
    case .sourcesList:
      let entries = try await service.listSources(caller: caller)
      let structured = try MCPJSONValue.fromEncodable(MCPSourcesListResponse(sources: entries))
      try MCPToolCatalog.validateOutput(structured, for: .sourcesList)
      return try makeNonMediaSuccessEnvelope(
        id: id,
        structuredContent: structured,
        protocolVersion: protocolVersion
      )

    case .itemsList(let source, let limit, let cursor):
      let page = try await service.listItems(
        source: source, limit: limit, cursor: cursor, caller: caller)
      let structured = try MCPJSONValue.fromEncodable(page)
      try MCPToolCatalog.validateOutput(structured, for: .itemsList)
      return try makeNonMediaSuccessEnvelope(
        id: id,
        structuredContent: structured,
        protocolVersion: protocolVersion
      )

    case .itemsSearch(let source, let query, let limit, let cursor):
      let page = try await service.searchItems(
        source: source, query: query, limit: limit, cursor: cursor, caller: caller)
      let structured = try MCPJSONValue.fromEncodable(page)
      try MCPToolCatalog.validateOutput(structured, for: .itemsSearch)
      return try makeNonMediaSuccessEnvelope(
        id: id,
        structuredContent: structured,
        protocolVersion: protocolVersion
      )

    case .itemRead(let source, let itemID):
      let detail = try await service.readItem(source: source, id: itemID, caller: caller)
      let structured = try MCPJSONValue.fromEncodable(MCPItemReadResponse(item: detail))
      try MCPToolCatalog.validateOutput(structured, for: .itemRead)
      return try makeNonMediaSuccessEnvelope(
        id: id,
        structuredContent: structured,
        protocolVersion: protocolVersion
      )

    case .photoPreview(let source, let itemID):
      let preview = try await service.previewPhoto(source: source, id: itemID, caller: caller)
      guard preview.mimeType == "image/jpeg",
        (1...1024).contains(preview.width),
        (1...1024).contains(preview.height),
        (1...Self.maxPreviewImageBytes).contains(preview.bytes)
      else {
        throw MCPErrorPayload.previewBlocked()
      }
      let structured = try MCPJSONValue.fromEncodable(preview.metadata)
      try MCPToolCatalog.validateOutput(structured, for: .photoPreview)
      return try makePhotoPreviewSuccessEnvelope(
        id: id,
        structuredContent: structured,
        base64Data: preview.base64Data,
        protocolVersion: protocolVersion
      )

    case .photosContactSheet(let source, let ids, let limit):
      let sheet = try await service.contactSheetPhotos(
        source: source, ids: ids, limit: limit, caller: caller)
      guard sheet.mimeType == "image/jpeg",
        (1...1024).contains(sheet.width),
        (1...1024).contains(sheet.height),
        (1...Self.maxPreviewImageBytes).contains(sheet.bytes),
        (1...9).contains(sheet.tiles.count)
      else {
        throw MCPErrorPayload.previewBlocked()
      }
      let structured = try MCPJSONValue.fromEncodable(sheet.metadata)
      try MCPToolCatalog.validateOutput(structured, for: .photosContactSheet)
      return try makePhotoPreviewSuccessEnvelope(
        id: id,
        structuredContent: structured,
        base64Data: sheet.base64Data,
        protocolVersion: protocolVersion
      )
    }
  }

  private func makeNonMediaSuccessEnvelope(
    id: MCPJSONValue,
    structuredContent: MCPJSONValue,
    protocolVersion: MCPProtocolVersion
  ) throws -> MCPJSONValue {
    let serializedText = try structuredContent.serializedString()
    var result: [String: MCPJSONValue] = [
      "content": .array([
        .object([
          "type": .string("text"),
          "text": .string(serializedText),
        ])
      ]),
      "structuredContent": structuredContent,
    ]
    if protocolVersion == .v20260728 {
      result["resultType"] = .string("complete")
    }
    let envelope = makeResultEnvelope(id: id, result: .object(result))
    if try envelope.serializedByteCount() > Self.maxNonMediaResponseBytes {
      throw MCPErrorPayload.resultTooLarge()
    }
    return envelope
  }

  private func makePhotoPreviewSuccessEnvelope(
    id: MCPJSONValue,
    structuredContent: MCPJSONValue,
    base64Data: String,
    protocolVersion: MCPProtocolVersion
  ) throws -> MCPJSONValue {
    var result: [String: MCPJSONValue] = [
      "content": .array([
        .object([
          "type": .string("image"),
          "data": .string(base64Data),
          "mimeType": .string("image/jpeg"),
        ])
      ]),
      "structuredContent": structuredContent,
    ]
    if protocolVersion == .v20260728 {
      result["resultType"] = .string("complete")
    }
    let envelope = makeResultEnvelope(id: id, result: .object(result))
    if try envelope.serializedByteCount() > Self.maxPreviewResponseBytes {
      throw MCPErrorPayload.resultTooLarge()
    }
    return envelope
  }

  private func makeToolErrorEnvelope(
    id: MCPJSONValue,
    payload: MCPErrorPayload,
    protocolVersion: MCPProtocolVersion
  ) -> MCPJSONValue {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    let encodedText: String
    if let data = try? encoder.encode(payload), let text = String(data: data, encoding: .utf8) {
      encodedText = text
    } else {
      encodedText =
        "{\"code\":\"SERVICE_UNAVAILABLE\",\"retryable\":true,\"retryAfterSeconds\":10,\"hint\":\"retry\"}"
    }

    var result: [String: MCPJSONValue] = [
      "isError": .bool(true),
      "content": .array([
        .object([
          "type": .string("text"),
          "text": .string(encodedText),
        ])
      ]),
    ]
    if protocolVersion == .v20260728 {
      result["resultType"] = .string("complete")
    }
    return makeResultEnvelope(id: id, result: .object(result))
  }

  private func executeWithTimeout<T: Sendable>(
    timeout: Duration,
    operation: @escaping @Sendable () async throws -> T
  ) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
      group.addTask {
        try await operation()
      }
      group.addTask {
        try await Task.sleep(for: timeout)
        throw MCPTimeoutError()
      }
      guard let first = try await group.next() else {
        throw CancellationError()
      }
      group.cancelAll()
      return first
    }
  }
}
