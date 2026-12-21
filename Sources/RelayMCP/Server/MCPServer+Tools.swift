import Foundation
import RelayReadModel

private enum DispatchArguments: Sendable {
  case phone(MCPPhoneAccess, [String: MCPJSONValue])
  case source(MCPValidatedToolArguments)
  case mail(MCPMailAccess, MCPAssistantMailTool.Request)
}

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

    let start = ContinuousClock.now
    let caller = callerProvider()
    if rawName == Self.setupToolName, localPairing != nil {
      return await pairLocal(
        id: id, args: params["arguments"], caller: caller, version: protocolVersion)
    }
    let validatedArgs: DispatchArguments
    do {
      if rawName == "phone_history", let phoneAccess,
        let args = (params["arguments"] ?? .object([:])).objectValue
      {
        validatedArgs = .phone(phoneAccess, args)
      } else if let tool = MCPAssistantMailTool(rawValue: rawName), let mail {
        validatedArgs = .mail(mail, try tool.validate(params["arguments"]))
      } else {
        validatedArgs = .source(
          try MCPToolCatalog.validateArguments(
            params["arguments"], for: rawName, revision: caller.catalogRevision))
      }
    } catch {
      return makeErrorEnvelope(id: id, code: -32602, message: "Invalid params")
    }

    let cutoff = start.advanced(by: configuration.requestTimeout)
    let deadline = min(cutoff, MCPReadBudget.deadline ?? cutoff)
    do {
      return try await MCPRequestDeadline.run(until: deadline) {
        self.policyReloadHandler?()
        let recheck = self.service.makeReturnCheck(caller: caller)
        let result: MCPJSONValue
        switch validatedArgs {
        case .phone(let access, let args):
          try await recheck()
          let phones = try access.visible(caller)
          let (data, jpeg) = try access.read(args, phones: phones)
          if let jpeg {
            result = try await self.makePhotoPreviewSuccessEnvelope(
              id: id, structuredContent: data, base64Data: jpeg, protocolVersion: protocolVersion)
          } else {
            result = try await self.makeNonMediaSuccessEnvelope(
              id: id, remote: false, structuredContent: data, protocolVersion: protocolVersion)
          }
          try await recheck()
          guard try access.visible(caller) == phones else { throw MCPErrorPayload.consentChanged() }
        case .source(let arguments):
          result = try await self.runValidatedToolCall(
            id: id, args: arguments, caller: caller, protocolVersion: protocolVersion)
        case .mail(let access, let request):
          try await recheck()
          guard self.callerProvider() == caller else { throw MCPErrorPayload.consentChanged() }
          let output = try await access.execute(request, caller: caller)
          let structured: MCPJSONValue
          switch request {
          case .routes, .inbox: structured = MCPDataNotice.adding("assistant_notes", to: output)
          case .send, .ack: structured = output
          }
          result = try await self.makeNonMediaSuccessEnvelope(
            id: id, remote: caller.isRemote, structuredContent: structured,
            protocolVersion: protocolVersion)
        }
        try Task.checkCancellation()
        self.policyReloadHandler?()
        try await recheck()
        guard self.callerProvider() == caller else { throw MCPErrorPayload.consentChanged() }
        return result
      }
    } catch let mcpError as MCPErrorPayload {
      return makeToolErrorEnvelope(id: id, payload: mcpError, protocolVersion: protocolVersion)
    } catch let error as AssistantMailError {
      let payload: MCPErrorPayload
      switch error {
      case .denied: payload = .sourceDenied()
      case .invalidInput, .conflict:
        return makeErrorEnvelope(id: id, code: -32602, message: "Invalid params")
      case .full, .unavailable: payload = .serviceUnavailable()
      }
      return makeToolErrorEnvelope(id: id, payload: payload, protocolVersion: protocolVersion)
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
        .filter { caller.allows(source: $0.source) }
        .map { entry in
          MCPApprovedSourceEntry(
            source: entry.source,
            canPreview: entry.canPreview && caller.allowsPreview,
            canReadContent: entry.canReadContent == true
              && caller.allowsContent(source: entry.source))
        }
      let structured = try MCPJSONValue.fromEncodable(MCPSourcesListResponse(sources: entries))
      try MCPToolCatalog.validateOutput(
        structured, for: .sourcesList, revision: caller.catalogRevision)
      return try makeNonMediaSuccessEnvelope(
        id: id, remote: caller.isRemote,
        structuredContent: structured,
        protocolVersion: protocolVersion
      )

    case .itemsList(let source, let limit, let cursor):
      guard caller.allows(source: source) else { throw MCPErrorPayload.sourceDenied() }
      let page = try await service.listItems(
        source: source, limit: limit, cursor: cursor, caller: caller)
      guard page.items.allSatisfy({ $0.source == source }) else {
        throw MCPErrorPayload.itemUnavailable()
      }
      let structured = try MCPJSONValue.fromEncodable(page)
      try MCPToolCatalog.validateOutput(
        structured, for: .itemsList, revision: caller.catalogRevision)
      return try makeNonMediaSuccessEnvelope(
        id: id, remote: caller.isRemote,
        structuredContent: MCPDataNotice.adding(source.rawValue, to: structured),
        protocolVersion: protocolVersion
      )

    case .itemsSearch(let source, let query, let limit, let cursor):
      guard caller.allows(source: source) else { throw MCPErrorPayload.sourceDenied() }
      let page = try await service.searchItems(
        source: source, query: query, limit: limit, cursor: cursor, caller: caller)
      guard page.items.allSatisfy({ $0.source == source }) else {
        throw MCPErrorPayload.itemUnavailable()
      }
      let structured = try MCPJSONValue.fromEncodable(page)
      try MCPToolCatalog.validateOutput(
        structured, for: .itemsSearch, revision: caller.catalogRevision)
      return try makeNonMediaSuccessEnvelope(
        id: id, remote: caller.isRemote,
        structuredContent: MCPDataNotice.adding(source.rawValue, to: structured),
        protocolVersion: protocolVersion
      )

    case .itemRead(let source, let itemID):
      guard caller.allowsContent(source: source) else { throw MCPErrorPayload.sourceDenied() }
      let detail = try await service.readItem(source: source, id: itemID, caller: caller)
      let structured = try MCPJSONValue.fromEncodable(MCPItemReadResponse(item: detail))
      guard structured["item"]?["source"] == .string(source.rawValue) else {
        throw MCPErrorPayload.itemUnavailable()
      }
      try MCPToolCatalog.validateOutput(
        structured, for: .itemRead, revision: caller.catalogRevision)
      return try makeNonMediaSuccessEnvelope(
        id: id, remote: caller.isRemote,
        structuredContent: MCPDataNotice.adding(source.rawValue, to: structured),
        protocolVersion: protocolVersion
      )

    case .photoPreview(let source, let itemID):
      guard caller.allows(source: source), caller.allowsPreview else {
        throw MCPErrorPayload.previewBlocked()
      }
      let preview = try await service.previewPhoto(source: source, id: itemID, caller: caller)
      guard preview.id == itemID, preview.mimeType == "image/jpeg",
        (1...1024).contains(preview.width),
        (1...1024).contains(preview.height),
        (1...Self.maxPreviewImageBytes).contains(preview.bytes)
      else {
        throw MCPErrorPayload.previewBlocked()
      }
      let structured = try MCPJSONValue.fromEncodable(preview.metadata)
      try MCPToolCatalog.validateOutput(
        structured, for: .photoPreview, revision: caller.catalogRevision)
      return try makePhotoPreviewSuccessEnvelope(
        id: id,
        structuredContent: MCPDataNotice.adding(source.rawValue, to: structured),
        base64Data: preview.base64Data,
        protocolVersion: protocolVersion
      )

    case .photosContactSheet(let source, let ids, let limit):
      guard caller.allows(source: source), caller.allowsPreview else {
        throw MCPErrorPayload.previewBlocked()
      }
      let sheet = try await service.contactSheetPhotos(
        source: source, ids: ids, limit: limit, caller: caller)
      guard sheet.mimeType == "image/jpeg",
        (1...1024).contains(sheet.width),
        (1...1024).contains(sheet.height),
        (1...Self.maxPreviewImageBytes).contains(sheet.bytes),
        MCPToolValidator.matchesSheet(sheet.tiles, ids: ids, limit: limit)
      else {
        throw MCPErrorPayload.previewBlocked()
      }
      let structured = try MCPJSONValue.fromEncodable(sheet.metadata)
      try MCPToolCatalog.validateOutput(
        structured, for: .photosContactSheet, revision: caller.catalogRevision)
      return try makePhotoPreviewSuccessEnvelope(
        id: id,
        structuredContent: MCPDataNotice.adding(source.rawValue, to: structured),
        base64Data: sheet.base64Data,
        protocolVersion: protocolVersion
      )
    }
  }

  private func makeNonMediaSuccessEnvelope(
    id: MCPJSONValue,
    remote: Bool,
    structuredContent: MCPJSONValue,
    protocolVersion: MCPProtocolVersion
  ) throws -> MCPJSONValue {
    // The gateway replaces the tunnel UUID with the original client ID. Its 128 UTF-16
    // units may each need a six-byte JSON escape, plus quotes. Allow the larger profile
    // even if the Mac saw a legacy request. Leave local responses at their exact limit.
    var limit = Self.maxNonMediaResponseBytes
    if remote {
      limit -= max(0, 128 * 6 + 2 - (try id.serializedByteCount()))
      if protocolVersion != .v20260728 { limit -= #","resultType":"complete""#.utf8.count }
    }
    // Re-encode both representations after each reduction. A byte slice would corrupt JSON,
    // split Unicode scalars, or leave the original text in one of the two representations.
    var candidate = structuredContent
    while true {
      let envelope = try nonMediaEnvelope(
        id: id, value: candidate, protocolVersion: protocolVersion)
      let size = try envelope.serializedByteCount()
      guard size > limit else { return envelope }
      guard let reduced = Self.reducingText(in: candidate) else {
        // For fixed fields the gateway still checks the actual final encoding.
        if size <= Self.maxNonMediaResponseBytes { return envelope }
        throw MCPErrorPayload.resultTooLarge()
      }
      candidate = reduced
    }
  }

  private static func reducingText(in structured: MCPJSONValue) -> MCPJSONValue? {
    // The inbox has no cursor. Deliver a shorter batch of whole notes if
    // escaping exceeds the budget. The tail stays pending for the next poll.
    if var inbox = structured.objectValue, let messages = inbox["messages"]?.arrayValue,
      messages.count > 1
    {
      inbox["messages"] = .array(Array(messages.dropLast()))
      return .object(inbox)
    }
    // Discovery has no cursor. Prefer a complete list of approved peers over
    // optional reminders if heavily escaped labels and roles exceed the budget.
    if var result = structured.objectValue, let routes = result["routes"]?.arrayValue,
      routes.contains(where: { $0["recipientRole"] != nil })
    {
      result["routes"] = .array(
        routes.map { route in
          guard var row = route.objectValue else { return route }
          row.removeValue(forKey: "recipientRole")
          return .object(row)
        })
      return .object(result)
    }
    // Keep every row and the exact continuation. Dropping rows here would skip records.
    if var page = structured.objectValue, let items = page["items"]?.arrayValue,
      let name = items.first?["source"]?.stringValue, MCPSource(rawValue: name)?.isExpanded == true
    {
      var reduced = false
      page["items"] = .array(
        items.map { entry in
          guard var row = entry.objectValue, let snippet = row["snippet"]?.stringValue,
            !snippet.isEmpty
          else { return entry }
          row["snippet"] = .string(String(snippet.prefix(snippet.count / 2)))
          reduced = true
          return .object(row)
        })
      return reduced ? .object(page) : nil
    }
    guard var item = structured["item"]?.objectValue,
      let name = item["source"]?.stringValue, let source = MCPSource(rawValue: name),
      let fields = MCPExpandedField.fields(for: source)
    else { return nil }
    var changed = false
    for (key, field) in fields where field == .text {
      guard let text = item[key]?.stringValue, !text.isEmpty else { continue }
      item[key] = .string(String(text.prefix(text.count / 2)))
      changed = true
    }
    guard changed else { return nil }
    item["truncated"] = .bool(true)
    var reduced = structured.objectValue ?? [:]
    reduced["item"] = .object(item)
    return .object(reduced)
  }

  private func nonMediaEnvelope(
    id: MCPJSONValue, value structuredContent: MCPJSONValue, protocolVersion: MCPProtocolVersion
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
    return makeResultEnvelope(id: id, result: .object(result))
  }

  private func makePhotoPreviewSuccessEnvelope(
    id: MCPJSONValue,
    structuredContent: MCPJSONValue,
    base64Data: String,
    protocolVersion: MCPProtocolVersion
  ) throws -> MCPJSONValue {
    // Preserve the first image block for clients that index it directly.
    var blocks: [MCPJSONValue] = [
      .object([
        "type": .string("image"), "data": .string(base64Data),
        "mimeType": .string("image/jpeg"),
      ])
    ]
    if let notice = structuredContent["dataNotice"] {
      blocks.append(.object(["type": .string("text"), "text": notice]))
    }
    var result: [String: MCPJSONValue] = [
      "content": .array(blocks),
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

  func makeToolErrorEnvelope(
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

}
