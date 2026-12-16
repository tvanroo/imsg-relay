import Foundation
import IMsgCore

public struct RelayActivityEvent: Sendable, Equatable, Identifiable {
  public enum Level: String, Sendable {
    case info
    case relayed
    case skipped
    case warning
    case error
  }

  public let id: UUID
  public let timestamp: Date
  public let level: Level
  public let summary: String

  public init(
    id: UUID = UUID(),
    timestamp: Date = Date(),
    level: Level,
    summary: String
  ) {
    self.id = id
    self.timestamp = timestamp
    self.level = level
    self.summary = summary
  }
}

public struct BackfillProgress: Sendable, Equatable {
  public let scannedMessages: Int
  public let relayedEmails: Int
  public let skippedMessages: Int
  public let currentChatName: String
}

public enum RelaySourceError: LocalizedError {
  case messagesDisabled, contactsDisabled, inactive, contactsBusy, ambiguousChat

  public var errorDescription: String? {
    switch self {
    case .messagesDisabled: return "Select iMessage or SMS for this Google account first."
    case .contactsDisabled: return "Contact enrichment is off for this Google account."
    case .inactive: return "Resume this relay before starting a transfer."
    case .contactsBusy: return "A contact sync is already running for this Google account."
    case .ambiguousChat:
      return
        "Ambiguous chat. Delivery was skipped because the identifier does not match exactly one conversation."
    }
  }
}

/// Core orchestrator for live iMessage watching, same-sender burst batching,
/// Gmail import with thread rollover, historical backfill, and periodic contact enrichment.
public actor RelayService {
  private let messageStore: MessageStore
  private let relayStore: RelayStore
  private let gmailClient: any GmailAPIClient
  private let peopleClient: any PeopleAPIClient
  private let contactsDirectory: any ContactDirectoryProviding
  private let filter: RelayMessageFilter
  private let emailBuilder: EmailBuilder
  private let onEvent: (@Sendable (RelayActivityEvent) -> Void)?

  private var config: RelayConfig
  private var watchTask: Task<Void, Never>?
  private var contactSyncTask: Task<Void, Never>?
  private var activeContactSync: Task<ContactSyncReport, Error>?
  private var imports: [UUID: Task<GmailImportResult, Error>] = [:]
  private var importingRows: Set<Int64> = []
  private var revision: UInt64 = 0
  private var stopped = false
  // Never checkpoint past buffered live rows. Discarding a timer on stop or
  // reconfiguration must leave those rows available for a filtered replay.
  private var pendingRows: Set<Int64> = []
  private var highestProcessedRow: Int64 = 0
  private var failedRows: Set<Int64> = []
  private var recoveryTask: Task<Void, Never>?
  private var recoveryDelay = 15
  private var isRunning = false
  private var isPaused = false
  private var activeLiveWorkCount = 0
  private var lastLiveActivityAt: Date? = nil

  // Same-sender burst batching buffers keyed by chatID
  private struct PendingBatch {
    let chat: ChatInfo
    let isFromMe: Bool
    let senderKey: String
    var messages: [Message]
    var flushTask: Task<Void, Never>?
  }
  private var pendingBatches: [Int64: PendingBatch] = [:]

  public init(
    messageStore: MessageStore,
    relayStore: RelayStore,
    gmailClient: any GmailAPIClient,
    peopleClient: any PeopleAPIClient,
    contactsDirectory: any ContactDirectoryProviding = AppleContactsDirectory(),
    config: RelayConfig,
    onEvent: (@Sendable (RelayActivityEvent) -> Void)? = nil
  ) {
    self.messageStore = messageStore
    self.relayStore = relayStore
    self.gmailClient = gmailClient
    self.peopleClient = peopleClient
    self.contactsDirectory = contactsDirectory
    self.filter = RelayMessageFilter()
    self.emailBuilder = EmailBuilder()
    self.config = config
    self.onEvent = onEvent
  }

  public func updateConfig(_ newConfig: RelayConfig) {
    guard config != newConfig else { return }
    let contactsChanged =
      config.enableContactEnrichmentSync != newConfig.enableContactEnrichmentSync
    invalidateTransfers()
    self.config = newConfig
    emit(
      .info,
      "Configuration updated (dryRun=\(newConfig.dryRun), batch=\(newConfig.sameSenderBatchWindowSeconds)s, tapbacks=\(newConfig.relayTapbacks))"
    )
    if isRunning && !isPaused { startWatcher() }
    if contactsChanged {
      contactSyncTask?.cancel()
      contactSyncTask = nil
      if isRunning { startContactTimer() }
    }
  }

  private func invalidateTransfers() {
    revision &+= 1
    watchTask?.cancel()
    watchTask = nil
    activeContactSync?.cancel()
    for task in imports.values { task.cancel() }
    for batch in pendingBatches.values { batch.flushTask?.cancel() }
    pendingBatches.removeAll()
    pendingRows.removeAll()
    highestProcessedRow = 0
    failedRows.removeAll()
    resetRecovery()
  }

  public func setPaused(_ paused: Bool) {
    guard isPaused != paused else { return }
    self.isPaused = paused
    if paused {
      invalidateTransfers()
    } else if isRunning {
      startWatcher()
    }
    emit(.info, paused ? "Relay paused" : "Relay resumed")
  }

  public func runningState() -> (running: Bool, paused: Bool) {
    (isRunning, isPaused)
  }

  public func start() {
    guard !isRunning else { return }
    isRunning = true
    stopped = false
    isPaused = false
    startWatcher()
    startContactTimer()
  }

  /// Explicit opt-in to live delivery only. Ordinary starts resume each
  /// destination's own cursor, and historical imports always require backfill.
  public func startFromNow() throws {
    guard !isRunning else { return }
    if config.hasMessageSource {
      try relayStore.setLastProcessedRowID(messageStore.maxRowID())
    }
    start()
  }

  private func startWatcher() {
    guard config.hasMessageSource else { return }
    emit(.info, "Starting Messages relay watcher")
    watchTask = Task(priority: .userInitiated) { [weak self] in
      await self?.runWatchLoop()
    }
  }

  private func startContactTimer() {
    if config.enableContactEnrichmentSync {
      contactSyncTask = Task { [weak self] in
        await self?.runPeriodicContactSync()
      }
    }
  }

  public func stop() async {
    isRunning = false
    stopped = true
    invalidateTransfers()
    contactSyncTask?.cancel()
    contactSyncTask = nil
    try? relayStore.markActiveBackfillCleanlyInterrupted()
    emit(.info, "Relay stopped cleanly")
  }

  /// Called on macOS wake-from-sleep to refresh Contacts and immediately catch up missed messages.
  public func handleSystemWake() async {
    guard isRunning, !isPaused, config.hasMessageSource else { return }
    contactsDirectory.reload()
    guard activeLiveWorkCount == 0 else { return }
    watchTask?.cancel()
    startWatcher()
    emit(.info, "System woke from sleep — refreshed watcher & Contacts for catch-up")
  }

  // MARK: - Live Watch Loop

  private func runWatchLoop() async {
    let watcher = MessageWatcher(store: messageStore)
    while isRunning && !Task.isCancelled {
      do {
        let sinceRowID: Int64
        if let cursor = try relayStore.lastProcessedRowID() {
          sinceRowID = cursor
        } else {
          sinceRowID = try messageStore.maxRowID()
          try relayStore.setLastProcessedRowID(sinceRowID)
        }
        let watcherConfig = MessageWatcherConfiguration(
          debounceInterval: 0.35,
          fallbackPollInterval: 5,
          batchLimit: 100,
          includeReactions: config.relayTapbacks,
          attachmentWaitTimeout: 5
        )
        let stream = watcher.stream(
          chatID: nil,
          // MessageWatcher treats zero as "sample MAX later". A recorded
          // empty database must also catch its very first incoming row.
          sinceRowID: sinceRowID == 0 ? -1 : sinceRowID,
          configuration: watcherConfig
        )

        for try await message in stream {
          if Task.isCancelled || !isRunning { break }
          await handleIncomingMessage(message)
        }
      } catch is CancellationError {
        break
      } catch {
        emit(.error, "Watcher error: \(error.localizedDescription). Retrying in 5s...")
        try? await Task.sleep(nanoseconds: 5_000_000_000)
      }
    }
  }

  private func checkpoint(through row: Int64) {
    failedRows.remove(row)
    if failedRows.isEmpty { resetRecovery() }
    highestProcessedRow = max(row, highestProcessedRow)
    let oldest = min(pendingRows.min() ?? Int64.max, failedRows.min() ?? Int64.max)
    let safe = min(highestProcessedRow, oldest - 1)
    do {
      if safe > (try relayStore.lastProcessedRowID() ?? 0) {
        try relayStore.setLastProcessedRowID(safe)
      }
    } catch {
      emit(.warning, "Could not save the Messages checkpoint")
    }
  }

  private func resetRecovery() {
    recoveryTask?.cancel()
    recoveryTask = nil
    recoveryDelay = 15
  }

  /// Share one retry timer across an outage. Replay from the safe checkpoint
  /// to reload the original rows, apply current permissions and deduplicate.
  private func scheduleRecovery() {
    guard recoveryTask == nil, !failedRows.isEmpty, isRunning, !isPaused else { return }
    let delay = recoveryDelay
    recoveryDelay = min(300, delay * 2)
    recoveryTask = Task(priority: .utility) { [weak self] in
      do { try await Task.sleep(for: .seconds(delay)) } catch { return }
      await self?.replayFailedRows()
    }
  }

  private func replayFailedRows() {
    guard !Task.isCancelled else { return }
    recoveryTask = nil
    guard !failedRows.isEmpty, isRunning, !isPaused else { return }
    if activeLiveWorkCount == 0 {
      watchTask?.cancel()
      startWatcher()
    }
    scheduleRecovery()
  }

  private func allowsChat(_ chat: ChatInfo) throws -> Bool {
    guard config.restrictToSelectedServices, config.filterMode == .allowlist else { return true }
    return try messageStore.chatIdentifierUniquelyResolves(chat.identifier, to: chat.id)
  }

  private func handleIncomingMessage(_ message: Message) async {
    activeLiveWorkCount += 1
    lastLiveActivityAt = Date()
    defer {
      activeLiveWorkCount = max(0, activeLiveWorkCount - 1)
      lastLiveActivityAt = Date()
    }
    do {
      if !message.guid.isEmpty, try relayStore.isMessageRelayed(guid: message.guid) {
        checkpoint(through: message.rowID)
        return
      }

      guard let chat = try messageStore.chatInfo(chatID: message.chatID) else {
        failedRows.insert(message.rowID)
        scheduleRecovery()
        emit(.warning, "Skipping message row \(message.rowID): chat \(message.chatID) not found")
        return
      }
      let participants = (try? messageStore.participants(chatID: message.chatID)) ?? []

      let decision = filter.evaluate(
        message: message,
        chatIdentifier: chat.identifier,
        participants: participants,
        config: config
      )
      switch decision {
      case .skip(let reason):
        emit(.skipped, "Skipped [\(chat.name)] (\(reason))")
        checkpoint(through: message.rowID)
        return
      case .allow:
        break
      }

      guard try allowsChat(chat) else {
        emit(.warning, RelaySourceError.ambiguousChat.localizedDescription)
        checkpoint(through: message.rowID)
        return
      }
      guard pendingRows.insert(message.rowID).inserted else { return }
      let batchWindow = config.sameSenderBatchWindowSeconds
      if batchWindow <= 0 {
        await deliverLive(chat: chat, messages: [message])
        return
      }

      let senderKey = message.isFromMe ? "__ME__" : message.sender
      if var existing = pendingBatches[chat.id] {
        if existing.isFromMe == message.isFromMe && existing.senderKey == senderKey
          && existing.messages.first?.service == message.service
        {
          existing.messages.append(message)
          pendingBatches[chat.id] = existing
          return
        } else {
          // Sender changed in the same chat: flush immediately so the conversation stays natural back-and-forth!
          existing.flushTask?.cancel()
          pendingBatches.removeValue(forKey: chat.id)
          await deliverLive(chat: existing.chat, messages: existing.messages)
          guard !Task.isCancelled, isRunning, !isPaused else { return }
        }
      }

      let delayNS = UInt64(batchWindow) * 1_000_000_000
      let flushTask = Task { [weak self] in
        try? await Task.sleep(nanoseconds: delayNS)
        guard !Task.isCancelled else { return }
        await self?.flushBatch(for: chat.id)
      }
      pendingBatches[chat.id] = PendingBatch(
        chat: chat,
        isFromMe: message.isFromMe,
        senderKey: senderKey,
        messages: [message],
        flushTask: flushTask
      )
    } catch {
      failedRows.insert(message.rowID)
      scheduleRecovery()
      emit(.error, "Failed processing message \(message.rowID): \(error.localizedDescription)")
    }
  }

  private func flushBatch(for chatID: Int64) async {
    guard !Task.isCancelled else { return }
    guard let batch = pendingBatches.removeValue(forKey: chatID) else { return }
    // NOTE: Do NOT call `batch.flushTask?.cancel()` here — `flushBatch` is invoked BY
    // `batch.flushTask` itself after its timer expires, so cancelling it would cancel the
    // current Task and cause URLSession to throw `URLError(.cancelled)`.
    activeLiveWorkCount += 1
    lastLiveActivityAt = Date()
    defer {
      activeLiveWorkCount = max(0, activeLiveWorkCount - 1)
      lastLiveActivityAt = Date()
    }
    await deliverLive(chat: batch.chat, messages: batch.messages)
  }

  private func deliverLive(chat: ChatInfo, messages: [Message]) async {
    guard isRunning, !isPaused, !Task.isCancelled else { return }
    let version = revision
    let ok = await relayBatch(chat: chat, messages: messages, live: true)
    guard revision == version else { return }
    for message in messages {
      pendingRows.remove(message.rowID)
      if ok { failedRows.remove(message.rowID) } else { failedRows.insert(message.rowID) }
    }
    if !ok { scheduleRecovery() }
    if ok && !config.dryRun, let last = messages.map(\.rowID).max() {
      checkpoint(through: last)
    }
  }

  /// Pauses backfill work whenever live messages are actively arriving or relaying,
  /// so real-time texts always take strict priority over historical backfill.
  private func waitForLivePriority() async {
    while !Task.isCancelled {
      let recentLive = lastLiveActivityAt.map { Date().timeIntervalSince($0) < 2.5 } ?? false
      if activeLiveWorkCount == 0 && !recentLive {
        return
      }
      try? await Task.sleep(nanoseconds: 250_000_000)
    }
  }

  public func flushAllBatches() async {
    let version = revision
    let all = pendingBatches
    pendingBatches.removeAll()
    for batch in all.values { batch.flushTask?.cancel() }
    for (_, batch) in all {
      guard revision == version else { return }
      await deliverLive(chat: batch.chat, messages: batch.messages)
    }
  }

  // MARK: - Core Relay Pipeline

  @discardableResult
  private func relayBatch(chat: ChatInfo, messages: [Message], live: Bool = false) async -> Bool {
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
    guard importingRows.isDisjoint(with: rows) else { return false }
    importingRows.formUnion(rows)
    defer { importingRows.subtract(rows) }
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
          "[DRY-RUN] Would import \"\(built.subject)\" (\(messages.count) msg, \(built.includedAttachmentCount) att, rollover=\(built.isRollover))"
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
      imports[id] = task
      defer { imports[id] = nil }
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

  // MARK: - Contact Enrichment Sync

  public func runContactSync(dryRun: Bool? = nil, chatLimit: Int = 250) async throws
    -> ContactSyncReport
  {
    guard config.enableContactEnrichmentSync else { throw RelaySourceError.contactsDisabled }
    guard !stopped, !isPaused else { throw RelaySourceError.inactive }
    guard activeContactSync == nil else { throw RelaySourceError.contactsBusy }
    try Task.checkCancellation()
    let chats = try messageStore.listChats(limit: chatLimit)
    var allHandles: [String] = []
    for chat in chats {
      if let participants = try? messageStore.participants(chatID: chat.id) {
        allHandles.append(contentsOf: participants)
      }
    }
    let engine = ContactSyncEngine(
      peopleClient: peopleClient,
      contactsDirectory: contactsDirectory,
      store: relayStore
    )
    let effectiveDryRun = config.dryRun || dryRun == true
    let task = Task { [allHandles, config] in
      try await engine.runSync(handles: allHandles, config: config, dryRun: effectiveDryRun)
    }
    activeContactSync = task
    defer { activeContactSync = nil }
    let report = try await withTaskCancellationHandler {
      try await task.value
    } onCancel: {
      task.cancel()
    }
    emit(
      .info,
      "Contacts sync\(effectiveDryRun ? " [DRY-RUN]" : ""): \(report.appendedCount) appended, \(report.createdCount) created, \(report.skippedCount) skipped"
    )
    return report
  }

  private func runPeriodicContactSync() async {
    while isRunning && !Task.isCancelled {
      if config.enableContactEnrichmentSync && !isPaused {
        do {
          _ = try await runContactSync(dryRun: config.dryRun)
        } catch {
          emit(.warning, "Periodic contact sync failed: \(error.localizedDescription)")
        }
      }
      let intervalNS = UInt64(max(5, config.contactSyncIntervalMinutes)) * 60 * 1_000_000_000
      try? await Task.sleep(nanoseconds: intervalNS)
    }
  }

  private func emit(_ level: RelayActivityEvent.Level, _ summary: String) {
    onEvent?(RelayActivityEvent(level: level, summary: summary))
  }
}
