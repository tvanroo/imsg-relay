import Foundation
import IMsgCore
import IMsgRelayCore
import RelayCore

// MARK: - Shared Message Eligibility & Projection

public enum MessageProjectionHelper {
  // The same adapter serves multiple assistants. Gate name resolution before search,
  // ranking and projection, including the recent-message fallback in live searches.
  @TaskLocal private static var contactsAllowed = false
  static var canResolveNames: Bool { contactsAllowed }

  static func withContactsAccess<Result: Sendable>(
    policy: MCPPolicySnapshot, caller: MCPCallerKind, checker: any TCCAuthorizationChecking,
    read: () async throws -> Result
  ) async throws -> Result {
    guard policy.isAllowed(source: .contacts, for: caller),
      await checker.status(for: .contacts) == .authorized
    else {
      return try await $contactsAllowed.withValue(false) { try await read() }
    }

    MCPReadBudget.checks?.require(checker, source: .contacts)
    let result = try await $contactsAllowed.withValue(true) { try await read() }
    guard await checker.status(for: .contacts) == .authorized else {
      throw MCPErrorPayload.tccRequired()
    }
    return result
  }

  public static func liveConfig() -> RelayConfig {
    liveConfig(RelayConfigStore())
  }

  static func liveConfig(_ store: RelayConfigStore) -> RelayConfig {
    // A missing config is a supported first run. Corrupt or unreadable filters
    // must never silently become an unrestricted inbox.
    (try? store.load()) ?? RelayConfig(relayIMessages: false, relaySMS: false)
  }

  public static func isEligible(
    message: Message,
    chatIdentifier: String,
    participants: [String],
    config: RelayConfig,
    filter: RelayMessageFilter = RelayMessageFilter(),
    normalizer: RelayPhoneNormalizer = RelayPhoneNormalizer()
  ) -> Bool {
    guard message.unsentAt == nil, message.mutationEvent != .unsent else { return false }
    let trimmed = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
    if !message.isFromMe {
      if normalizer.isShortCode(message.sender) || normalizer.isShortCode(chatIdentifier) {
        return false
      }
      if RelayMessageFilter.looksLikeOTPMessage(trimmed) {
        return false
      }
    }
    return filter.evaluate(
      message: message,
      chatIdentifier: chatIdentifier,
      participants: participants,
      config: config
    ).isAllowed
  }

  public static func normalize(
    message: Message,
    chatName: String,
    chatIdentifier: String,
    participants: [String],
    contacts: (any ContactDirectoryProviding)? = nil
  ) -> NormalizedSourceRecord {
    let rawHandle = message.sender.isEmpty ? (participants.first ?? chatIdentifier) : message.sender
    let resolvedName: String
    if contactsAllowed, let contacts, !rawHandle.isEmpty {
      resolvedName = contacts.resolve(handle: rawHandle).displayLabel
    } else {
      resolvedName = rawHandle
    }

    let titleCandidate = !chatName.isEmpty ? chatName : resolvedName
    let title = titleCandidate.isEmpty ? "Message" : titleCandidate
    let participant =
      resolvedName.isEmpty ? (chatIdentifier.isEmpty ? "Unknown" : chatIdentifier) : resolvedName
    let snippetSource =
      message.text.isEmpty
      ? (message.attachmentsCount > 0 ? "[\(message.attachmentsCount) attachment(s)]" : "")
      : message.text

    let direction: MCPMessageDirection = message.isFromMe ? .outbound : .inbound
    let service = MCPMessageService(rawService: message.service)
    let rawKey = "\(message.chatID):\(message.rowID)"

    return NormalizedSourceRecord(
      source: .messages,
      rawRecordKey: rawKey,
      timestamp: message.date,
      title: title,
      snippet: snippetSource,
      hasPreview: false,
      searchableFields: [message.text, participant, rawHandle, chatName],
      payload: .message(
        direction: direction,
        service: service,
        participant: participant,
        text: message.text
      )
    )
  }
}

// MARK: - Live Messages Adapter

public final class MessagesSourceAdapter: MessagesSourceReading, Sendable {
  private let storeProvider: @Sendable () throws -> MessageStore
  private let configProvider: @Sendable () -> RelayConfig
  private let contactsDirectory: (any ContactDirectoryProviding)?
  private let filter = RelayMessageFilter()
  private let normalizer = RelayPhoneNormalizer()

  public init(
    storeProvider: (@Sendable () throws -> MessageStore)? = nil,
    configProvider: @escaping @Sendable () -> RelayConfig = {
      MessageProjectionHelper.liveConfig()
    },
    contactsDirectory: (any ContactDirectoryProviding)? = nil
  ) {
    self.storeProvider =
      storeProvider ?? {
        try MessageStore(path: MessageStore.defaultPath, readDeadline: MCPReadBudget.cutoff)
      }
    self.configProvider = configProvider
    self.contactsDirectory = contactsDirectory
  }

  private struct Conversation {
    let id: Int64
    let identifier: String
    let name: String
    let participants: [String]
    let identity: String
  }

  private func conversation(_ id: Int64, in store: MessageStore, config: RelayConfig) throws
    -> Conversation?
  {
    guard id > 0, let chat = try store.chatInfo(chatID: id), chat.id == id else { return nil }
    let identifier = chat.identifier.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !identifier.isEmpty else { return nil }
    if config.filterMode == .allowlist,
      config.includedChatIdentifiers.contains(where: {
        $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == identifier.lowercased()
      }), try !store.chatIdentifierUniquelyResolves(identifier, to: id)
    {
      return nil
    }
    let participants = try store.participants(chatID: id)
    if participants.isEmpty, config.filterMode == .denylist, !config.excludedHandles.isEmpty {
      return nil
    }
    let membership = participants.map { "\($0.utf8.count):\($0)" }.joined()
    return Conversation(
      id: id, identifier: identifier, name: chat.name.isEmpty ? identifier : chat.name,
      participants: participants, identity: ReaderPrivacy.key(chat.guid, identifier, membership))
  }

  private func project(_ message: Message, chat: Conversation, config: RelayConfig)
    -> NormalizedSourceRecord?
  {
    guard message.chatID == chat.id, message.rowID > 0,
      MessageProjectionHelper.isEligible(
        message: message, chatIdentifier: chat.identifier, participants: chat.participants,
        config: config, filter: filter, normalizer: normalizer)
    else { return nil }

    var record = MessageProjectionHelper.normalize(
      message: message, chatName: chat.name, chatIdentifier: chat.identifier,
      participants: chat.participants, contacts: contactsDirectory)
    record.messageIdentity = ReaderPrivacy.key(
      chat.identity, message.guid,
      String(message.editedAt?.timeIntervalSinceReferenceDate.bitPattern ?? 0))
    return record
  }

  private func read<T>(
    _ operation: (MessageStore, RelayConfig, ContinuousClock.Instant) throws -> T
  )
    throws -> T
  {
    let deadline = MCPReadBudget.cutoff
    try check(deadline)
    do {
      let config = configProvider()
      guard config.relayIMessages || config.relaySMS else { throw MCPErrorPayload.sourceDenied() }
      let store = try storeProvider()
      if let path = config.messagesDBPath,
        NSString(string: path).expandingTildeInPath != store.path
      {
        throw MCPErrorPayload.itemUnavailable()
      }
      let result = try store.withReadDeadline(deadline) { try operation(store, config, deadline) }
      // A long search or contact lookup may outlive the filters it started with.
      guard config == configProvider() else { throw MCPErrorPayload.itemUnavailable() }
      try check(deadline)
      return result
    } catch let error as MCPErrorPayload {
      throw error
    } catch {
      try Task.checkCancellation()
      throw MCPErrorPayload.serviceUnavailable()
    }
  }

  private func check(_ deadline: ContinuousClock.Instant) throws {
    try Task.checkCancellation()
    guard ContinuousClock.now < deadline else { throw MCPErrorPayload.serviceUnavailable() }
  }

  public func listEligibleMessages(limitHint: Int) async throws -> [NormalizedSourceRecord] {
    try read { store, config, deadline in
      try recent(in: store, config: config, limitHint: limitHint, deadline: deadline)
    }
  }

  private func recent(
    in store: MessageStore, config: RelayConfig, limitHint: Int, deadline: ContinuousClock.Instant
  ) throws -> [NormalizedSourceRecord] {
    let target = min(500, max(25, limitHint))
    let perChatBatch = min(target * 2, 200)
    var collected: [NormalizedSourceRecord] = []
    var seenRowIDs: Set<Int64> = []
    for chat in try store.listChats(limit: 250) {
      try check(deadline)
      if collected.count >= target {
        collected.sort(by: NormalizedSourceRecord.newestFirstOrder)
        if let cutoff = collected[target - 1].timestamp, chat.lastMessageAt < cutoff {
          break
        }
      }

      guard let current = try conversation(chat.id, in: store, config: config) else { continue }
      for message in try store.messages(chatID: chat.id, limit: perChatBatch) {
        try check(deadline)
        guard seenRowIDs.insert(message.rowID).inserted,
          let record = project(message, chat: current, config: config)
        else { continue }
        collected.append(record)
      }
    }
    return collected.sorted(by: NormalizedSourceRecord.newestFirstOrder)
  }

  public func searchEligibleMessages(query: String, limitHint: Int) async throws
    -> [NormalizedSourceRecord]
  {
    try read { store, config, deadline in
      let limit = min(250, max(25, limitHint))
      let matched = try store.searchMessages(query: query, match: "substring", limit: limit * 4)
      let normalizedQuery = query.precomposedStringWithCanonicalMapping
      var chats: [Int64: Conversation] = [:]
      var records: [Int64: NormalizedSourceRecord] = [:]
      for msg in matched {
        try check(deadline)
        if chats[msg.chatID] == nil {
          chats[msg.chatID] = try conversation(msg.chatID, in: store, config: config)
        }
        guard let chat = chats[msg.chatID], let record = project(msg, chat: chat, config: config),
          record.matchesLiteralQuery(normalizedQuery)
        else { continue }
        records[msg.rowID] = record
      }
      // Match recent conversation and contact names under the same filters and deadline.
      let fallback = try recent(in: store, config: config, limitHint: limit * 2, deadline: deadline)
      var combined = Array(records.values)
      var seen = Set(combined.map(\.rawRecordKey))
      for item in fallback where seen.insert(item.rawRecordKey).inserted {
        try check(deadline)
        if item.matchesLiteralQuery(normalizedQuery) { combined.append(item) }
      }
      return combined.sorted(by: NormalizedSourceRecord.newestFirstOrder)
    }
  }

  private func lookup(_ rawKey: String, in store: MessageStore, config: RelayConfig) throws
    -> NormalizedSourceRecord?
  {
    let parts = rawKey.split(separator: ":", maxSplits: 1)
    guard parts.count == 2, let chatID = Int64(parts[0]), chatID > 0,
      let rowID = Int64(parts[1]), rowID > 0, rawKey == "\(chatID):\(rowID)",
      let chat = try conversation(chatID, in: store, config: config)
    else { return nil }
    let page = try store.messagesAfterPage(afterRowID: rowID - 1, chatID: chatID, limit: 1)
    guard let msg = page.messages.first, msg.rowID == rowID else { return nil }
    return project(msg, chat: chat, config: config)
  }

  public func readEligibleMessage(matching keyMatch: MCPRecordKeyMatch) async throws
    -> NormalizedSourceRecord?
  {
    try read { store, config, deadline in
      if case .exact(let rawKey) = keyMatch {
        return try lookup(rawKey, in: store, config: config)
      }
      return try recent(in: store, config: config, limitHint: 250, deadline: deadline)
        .first { keyMatch.matches($0.rawRecordKey) }
    }
  }

  func verify(_ records: [NormalizedSourceRecord]) async throws {
    guard !records.isEmpty else { return }
    try read { store, config, deadline in
      for record in records {
        try check(deadline)
        guard record.source == .messages,
          try lookup(record.rawRecordKey, in: store, config: config) == record
        else { throw MCPErrorPayload.itemUnavailable() }
      }
    }
  }
}
