import Foundation
import IMsgCore

extension RelayService {
  // MARK: - Core Relay Pipeline

  @discardableResult
  func relayBatch(chat: ChatInfo, messages: [Message], live: Bool = false) async -> Bool {
    guard !stopped, !isPaused, !Task.isCancelled, config.hasMessageSource else { return false }
    let version = revision
    let participantHandles = (try? messageStore.participants(chatID: chat.id)) ?? []
    // Double-check deduplication right before import (guards against live/backfill overlap)
    let unrelayed = messages.filter { msg in
      filter.evaluate(
        message: msg, chatIdentifier: chat.identifier, participants: participantHandles,
        config: config
      ).isAllowed
        && (msg.guid.isEmpty || ((try? relayStore.isMessageRelayed(guid: msg.guid)) != true))
    }
    guard !unrelayed.isEmpty else { return live }
    let messages = unrelayed
    // An actor can admit a second task while Gmail is suspended. Never issue
    // overlapping imports of the same row from the watcher and a backfill.
    let rows = Set(messages.map(\.rowID))
    guard reserveImportRows(rows) else { return false }
    defer { releaseImportRows(rows) }
    let chatLabel = chat.name.isEmpty ? chat.identifier : chat.name
    do {
      guard try allowsChat(chat) else { throw RelaySourceError.ambiguousChat }
      let participantCards = participantHandles.map { contactsDirectory.resolve(handle: $0) }
      let myCard: ResolvedContactCard? =
        config.userEmail.isEmpty
        ? nil
        : contactsDirectory.resolve(handle: config.userEmail)
      let firstMsg = messages.first!
      let senderCard: ResolvedContactCard? =
        firstMsg.isFromMe
        ? nil
        : contactsDirectory.resolve(handle: firstMsg.sender)

      var attachmentsByMsg: [Int64: [AttachmentMeta]] = [:]
      for msg in messages
      where msg.attachmentsCount > 0 && (config.relayImages || config.relayOtherAttachments) {
        if let metas = try? messageStore.attachments(for: msg.rowID) {
          attachmentsByMsg[msg.rowID] = metas
        }
      }

      let existingThread = try relayStore.threadState(for: chat.identifier)
      let willRollover = (existingThread?.messageCount ?? 0) >= config.threadRolloverLimit
      let recap =
        willRollover && !config.hasScopedServices
        ? (try relayStore.recentRecapMessages(
          chatIdentifier: chat.identifier, limit: config.rolloverRecapMessageCount))
        : []

      let built = emailBuilder.build(
        messages: messages,
        chat: chat,
        participants: participantCards,
        senderCard: senderCard,
        myCard: myCard,
        attachmentsByMessageID: attachmentsByMsg,
        existingThread: existingThread,
        rolloverRecap: recap,
        config: config
      )

      if config.dryRun {
        emit(
          .relayed,
          "[DRY-RUN] Would import \"\(built.subject)\" (\(messages.count) msg, "
            + "\(built.includedAttachmentCount) att, rollover=\(built.isRollover))"
        )
        return true
      }

      let id = UUID()
      let task = Task { [gmailClient, config] in
        try Task.checkCancellation()
        let labelMap = try await gmailClient.ensureLabels(
          names: built.labelNames, clientID: config.oauthClientID)
        var labelIDs = built.labelNames.compactMap { labelMap[$0] }
        if !config.skipInbox {
          labelIDs.append("INBOX")
        }
        if !config.markAsRead {
          labelIDs.append("UNREAD")
        }
        try Task.checkCancellation()
        guard try self.allowsChat(chat) else { throw RelaySourceError.ambiguousChat }
        return try await gmailClient.importMessage(
          rawMime: built.rawMimeData,
          labelIDs: labelIDs,
          threadID: built.gmailThreadID,
          clientID: config.oauthClientID
        )
      }
      trackImport(task, id: id)
      defer { trackImport(nil, id: id) }
      let result = try await withTaskCancellationHandler {
        try await task.value
      } onCancel: {
        task.cancel()
      }

      let maxRowID = messages.map(\.rowID).max() ?? 0
      try relayStore.recordRelayedMessages(
        guids: messages.map(\.guid),
        chatID: chat.id,
        maxRowID: maxRowID,
        gmailMessageID: result.messageID,
        gmailThreadID: result.threadID
      )

      let newCount = built.isRollover ? 1 : ((existingThread?.messageCount ?? 0) + 1)
      let firstAt =
        built.isRollover
        ? messages.first!.date : (existingThread?.firstMessageAt ?? messages.first!.date)
      try relayStore.upsertThreadState(
        ThreadStateRecord(
          chatIdentifier: chat.identifier,
          currentGmailThreadID: result.threadID,
          lastRFCMessageID: built.rfcMessageID,
          messageCount: newCount,
          partNumber: built.partNumber,
          subjectBase: built.subjectBase,
          firstMessageAt: firstAt,
          updatedAt: messages.last!.date
        ))

      if !config.hasScopedServices && revision == version {
        try relayStore.appendRecapMessages(
          chatIdentifier: chat.identifier,
          messages: built.recapEntries,
          keepLimit: max(config.rolloverRecapMessageCount * 2, 20)
        )
      }

      emit(
        .relayed,
        "Relayed \"\(built.subject)\" (\(messages.count) msg, \(built.includedAttachmentCount) att) -> thread \(result.threadID)"
      )
      return true
    } catch RelaySourceError.ambiguousChat {
      emit(.warning, RelaySourceError.ambiguousChat.localizedDescription)
      return live
    } catch {
      if revision != version || Task.isCancelled { return false }
      emit(.error, "Failed relaying batch for \(chatLabel): \(error.localizedDescription)")
      return false
    }
  }
}

extension RelayService {
  // MARK: - Historical Backfill

  public func runBackfill(
    since: Date,
    chatLimit: Int = 200,
    messagesPerChatLimit: Int = 500,
    progress: (@Sendable (BackfillProgress) -> Void)? = nil
  ) async throws -> BackfillProgress {
    guard config.hasMessageSource else { throw RelaySourceError.messagesDisabled }
    guard !stopped, !isPaused else { throw RelaySourceError.inactive }
    let version = revision
    let existingJob = try? relayStore.activeBackfillJob()
    var jobState = BackfillJobState(
      sinceDate: since,
      startedAt: existingJob?.startedAt ?? Date(),
      lastUpdatedAt: Date(),
      consecutiveUncleanStarts: (existingJob?.cleanlyInterrupted == true)
        ? 1
        : ((existingJob?.consecutiveUncleanStarts ?? 0) + 1),
      cleanlyInterrupted: false,
      scannedMessages: existingJob?.scannedMessages ?? 0,
      relayedEmails: existingJob?.relayedEmails ?? 0,
      skippedMessages: existingJob?.skippedMessages ?? 0
    )
    try? relayStore.saveActiveBackfillJob(jobState)

    let store = self.messageStore
    let chats = try await Task.detached(priority: .utility) {
      try store.listChats(limit: chatLimit)
    }.value
    var scanned = 0
    var relayed = 0
    var skipped = 0

    let filterObj = IMsgCore.MessageFilter(startDate: since)

    for chat in chats {
      guard version == revision else { throw CancellationError() }
      if Task.isCancelled {
        try? relayStore.markActiveBackfillCleanlyInterrupted()
        break
      }
      await waitForLivePriority()
      guard version == revision else { throw CancellationError() }
      guard chat.lastMessageAt >= since else { continue }
      let chatID = chat.id
      let fetched = try await Task.detached(priority: .utility) {
        let info = try store.chatInfo(chatID: chatID)
        let participants = (try? store.participants(chatID: chatID)) ?? []
        let rawMessages = try store.messages(
          chatID: chatID, limit: messagesPerChatLimit, filter: filterObj)
        return (info, participants, rawMessages)
      }.value
      guard version == revision else { throw CancellationError() }
      guard let info = fetched.0 else { continue }
      let participants = fetched.1
      let rawMessages = fetched.2
      // Process chronologically oldest -> newest so Gmail threading & rollovers stay ordered
      let chronological = rawMessages.reversed()

      var pendingGroup: [Message] = []
      var pendingSenderKey: String? = nil
      var chatAllowed: Bool?

      for msg in chronological {
        guard version == revision else { throw CancellationError() }
        if Task.isCancelled {
          try? relayStore.markActiveBackfillCleanlyInterrupted()
          break
        }
        scanned += 1
        if !msg.guid.isEmpty, (try? relayStore.isMessageRelayed(guid: msg.guid)) == true {
          skipped += 1
          continue
        }
        let decision = filter.evaluate(
          message: msg, chatIdentifier: info.identifier, participants: participants, config: config)
        guard decision.isAllowed else {
          skipped += 1
          continue
        }
        if chatAllowed == nil {
          chatAllowed = try allowsChat(info)
          if chatAllowed == false {
            emit(.warning, RelaySourceError.ambiguousChat.localizedDescription)
          }
        }
        guard chatAllowed == true else {
          skipped += 1
          continue
        }

        let senderKey = msg.isFromMe ? "__ME__" : msg.sender
        let window = TimeInterval(config.sameSenderBatchWindowSeconds)
        if let last = pendingGroup.last,
          pendingSenderKey == senderKey,
          last.service == msg.service,
          window > 0,
          msg.date.timeIntervalSince(last.date) <= window
        {
          pendingGroup.append(msg)
        } else {
          if !pendingGroup.isEmpty {
            await waitForLivePriority()
            guard version == revision else { throw CancellationError() }
            if await relayBatch(chat: info, messages: pendingGroup) {
              relayed += 1
            }
            pendingGroup.removeAll()
            try? await Task.sleep(nanoseconds: 350_000_000)
          }
          pendingGroup = [msg]
          pendingSenderKey = senderKey
        }
      }
      if !Task.isCancelled && !pendingGroup.isEmpty {
        await waitForLivePriority()
        guard version == revision else { throw CancellationError() }
        if await relayBatch(chat: info, messages: pendingGroup) {
          relayed += 1
        }
        pendingGroup.removeAll()
        try? await Task.sleep(nanoseconds: 350_000_000)
      }

      // Forward progress reached: reset crash counter and checkpoint progress
      guard version == revision else { throw CancellationError() }
      jobState.lastUpdatedAt = Date()
      jobState.consecutiveUncleanStarts = 0
      jobState.scannedMessages = scanned
      jobState.relayedEmails = relayed
      jobState.skippedMessages = skipped
      try? relayStore.saveActiveBackfillJob(jobState)

      let snap = BackfillProgress(
        scannedMessages: scanned,
        relayedEmails: relayed,
        skippedMessages: skipped,
        currentChatName: info.name.isEmpty ? info.identifier : info.name
      )
      progress?(snap)
    }

    guard version == revision else { throw CancellationError() }
    if !Task.isCancelled {
      try? relayStore.clearActiveBackfillJob()
    }

    let finalProgress = BackfillProgress(
      scannedMessages: scanned,
      relayedEmails: relayed,
      skippedMessages: skipped,
      currentChatName: Task.isCancelled ? "Paused" : "Done"
    )
    emit(
      .info,
      Task.isCancelled
        ? "Backfill paused cleanly (will auto-resume on next launch): scanned \(scanned), relayed \(relayed)"
        : "Backfill complete: scanned \(scanned), relayed \(relayed) emails, skipped \(skipped)"
    )
    return finalProgress
  }
}
