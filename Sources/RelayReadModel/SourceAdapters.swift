import Foundation
import IMsgCore
import IMsgRelayCore
import RelayCore

// MARK: - Shared Message Eligibility & Projection

public enum MessageProjectionHelper {
  // The same adapter serves multiple assistants. Gate name resolution before search,
  // ranking and projection, including the recent-message fallback in live searches.
  @TaskLocal private static var contactsAllowed = false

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

  public static func isEligible(
    message: Message,
    chatIdentifier: String,
    participants: [String],
    config: RelayConfig,
    filter: RelayMessageFilter = RelayMessageFilter(),
    normalizer: RelayPhoneNormalizer = RelayPhoneNormalizer()
  ) -> Bool {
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

public final class MessagesSourceAdapter: MessagesSourceReading, @unchecked Sendable {
  private let storeProvider: @Sendable () throws -> MessageStore
  private let configProvider: @Sendable () -> RelayConfig
  private let contactsDirectory: (any ContactDirectoryProviding)?
  private let filter = RelayMessageFilter()
  private let normalizer = RelayPhoneNormalizer()

  public init(
    storeProvider: @escaping @Sendable () throws -> MessageStore = { try MessageStore() },
    configProvider: @escaping @Sendable () -> RelayConfig = {
      (try? RelayConfigStore().load()) ?? RelayConfig()
    },
    contactsDirectory: (any ContactDirectoryProviding)? = nil
  ) {
    self.storeProvider = storeProvider
    self.configProvider = configProvider
    self.contactsDirectory = contactsDirectory
  }

  public func listEligibleMessages(limitHint: Int) async throws -> [NormalizedSourceRecord] {
    let store = try storeProvider()
    let config = configProvider()
    let target = max(25, limitHint)
    let chats = try store.listChats(limit: 250)

    var collected: [NormalizedSourceRecord] = []
    var seenRowIDs: Set<Int64> = []
    let perChatBatch = max(50, min(target * 2, 200))

    for chat in chats {
      if collected.count >= target {
        let sorted = collected.sorted(by: NormalizedSourceRecord.newestFirstOrder)
        if let cutoff = sorted[target - 1].timestamp, chat.lastMessageAt < cutoff {
          break
        }
      }

      let participants = (try? store.participants(chatID: chat.id)) ?? []
      let msgs = try store.messages(chatID: chat.id, limit: perChatBatch)
      for msg in msgs where seenRowIDs.insert(msg.rowID).inserted {
        guard
          MessageProjectionHelper.isEligible(
            message: msg,
            chatIdentifier: chat.identifier,
            participants: participants,
            config: config,
            filter: filter,
            normalizer: normalizer
          )
        else {
          continue
        }
        collected.append(
          MessageProjectionHelper.normalize(
            message: msg,
            chatName: chat.name,
            chatIdentifier: chat.identifier,
            participants: participants,
            contacts: contactsDirectory
          )
        )
      }
    }

    return collected.sorted(by: NormalizedSourceRecord.newestFirstOrder)
  }

  public func searchEligibleMessages(query: String, limitHint: Int) async throws
    -> [NormalizedSourceRecord]
  {
    let store = try storeProvider()
    let config = configProvider()
    let searchLimit = max(100, limitHint * 4)
    let matched = try store.searchMessages(query: query, match: "substring", limit: searchLimit)

    var chatInfoCache: [Int64: ChatInfo?] = [:]
    var participantsCache: [Int64: [String]] = [:]
    var recordsByRowID: [Int64: NormalizedSourceRecord] = [:]

    func appendIfEligible(_ msg: Message) {
      guard recordsByRowID[msg.rowID] == nil else { return }
      let info: ChatInfo?
      if let cached = chatInfoCache[msg.chatID] {
        info = cached
      } else {
        info = try? store.chatInfo(chatID: msg.chatID)
        chatInfoCache[msg.chatID] = info
      }
      let participants: [String]
      if let cached = participantsCache[msg.chatID] {
        participants = cached
      } else {
        participants = (try? store.participants(chatID: msg.chatID)) ?? []
        participantsCache[msg.chatID] = participants
      }
      let chatIdentifier = info?.identifier ?? ""
      guard
        MessageProjectionHelper.isEligible(
          message: msg,
          chatIdentifier: chatIdentifier,
          participants: participants,
          config: config,
          filter: filter,
          normalizer: normalizer
        )
      else {
        return
      }
      recordsByRowID[msg.rowID] = MessageProjectionHelper.normalize(
        message: msg,
        chatName: info?.name ?? "",
        chatIdentifier: chatIdentifier,
        participants: participants,
        contacts: contactsDirectory
      )
    }

    for msg in matched {
      appendIfEligible(msg)
    }

    // Also include recent eligible messages so queries matching participant/contact names work.
    let recent = try await listEligibleMessages(limitHint: max(50, limitHint * 2))
    let normalizedQuery = query.precomposedStringWithCanonicalMapping
    var combined = Array(recordsByRowID.values).filter { $0.matchesLiteralQuery(normalizedQuery) }
    var existingKeys = Set(combined.map(\.rawRecordKey))
    for item in recent where existingKeys.insert(item.rawRecordKey).inserted {
      if item.matchesLiteralQuery(normalizedQuery) {
        combined.append(item)
      }
    }

    return combined.sorted(by: NormalizedSourceRecord.newestFirstOrder)
  }

  public func readEligibleMessage(matching keyMatch: MCPRecordKeyMatch) async throws
    -> NormalizedSourceRecord?
  {
    let store = try storeProvider()
    let config = configProvider()

    if case .exact(let rawKey) = keyMatch {
      let parts = rawKey.split(separator: ":", maxSplits: 1)
      if parts.count == 2, let chatID = Int64(parts[0]), let rowID = Int64(parts[1]) {
        let page = try store.messagesAfterPage(afterRowID: rowID - 1, chatID: chatID, limit: 5)
        if let msg = page.messages.first(where: { $0.rowID == rowID }) {
          let info = try? store.chatInfo(chatID: chatID)
          let participants = (try? store.participants(chatID: chatID)) ?? []
          guard
            MessageProjectionHelper.isEligible(
              message: msg,
              chatIdentifier: info?.identifier ?? "",
              participants: participants,
              config: config,
              filter: filter,
              normalizer: normalizer
            )
          else {
            return nil
          }
          return MessageProjectionHelper.normalize(
            message: msg,
            chatName: info?.name ?? "",
            chatIdentifier: info?.identifier ?? "",
            participants: participants,
            contacts: contactsDirectory
          )
        }
      }
    }

    let recent = try await listEligibleMessages(limitHint: 250)
    return recent.first { keyMatch.matches($0.rawRecordKey) }
  }
}
