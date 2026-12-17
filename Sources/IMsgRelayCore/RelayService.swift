import Foundation
import IMsgCore

/// Core orchestrator for live iMessage watching, same-sender burst batching,
/// Gmail import with thread rollover, historical backfill, and periodic contact enrichment.
public actor RelayService {
  let messageStore: MessageStore
  let relayStore: RelayStore
  let gmailClient: any GmailAPIClient
  private let peopleClient: any PeopleAPIClient
  let contactsDirectory: any ContactDirectoryProviding
  let filter: RelayMessageFilter
  let emailBuilder: EmailBuilder
  private let onEvent: (@Sendable (RelayActivityEvent) -> Void)?

  private(set) var config: RelayConfig
  private var watchTask: Task<Void, Never>?
  private var contactSyncTask: Task<Void, Never>?
  private var activeContactSync: Task<ContactSyncReport, Error>?
  private var imports: [UUID: Task<GmailImportResult, Error>] = [:]
  private var importingRows: Set<Int64> = []
  private(set) var revision: UInt64 = 0
  private(set) var stopped = false
  // Never checkpoint past buffered live rows. Discarding a timer on stop or
  // reconfiguration must leave those rows available for a filtered replay.
  private var pendingRows: Set<Int64> = []
  private var highestProcessedRow: Int64 = 0
  private var failedRows: Set<Int64> = []
  private var recoveryTask: Task<Void, Never>?
  private var recoveryDelay = 15
  private var isRunning = false
  private(set) var isPaused = false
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
      "Configuration updated (dryRun=\(newConfig.dryRun), batch=\(newConfig.sameSenderBatchWindowSeconds)s, "
        + "tapbacks=\(newConfig.relayTapbacks))"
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

  func reserveImportRows(_ rows: Set<Int64>) -> Bool {
    guard importingRows.isDisjoint(with: rows) else { return false }
    importingRows.formUnion(rows)
    return true
  }

  func releaseImportRows(_ rows: Set<Int64>) {
    importingRows.subtract(rows)
  }

  func trackImport(_ task: Task<GmailImportResult, Error>?, id: UUID) {
    imports[id] = task
  }
}

extension RelayService {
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
    // After first activation, a preview must leave the durable cursor untouched.
    // A later filtered or duplicate row would otherwise skip earlier previewed mail.
    guard !config.dryRun else { return }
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

  func allowsChat(_ chat: ChatInfo) throws -> Bool {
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
    if ok, let last = messages.map(\.rowID).max() {
      checkpoint(through: last)
    }
  }

  /// Pauses backfill work whenever live messages are actively arriving or relaying,
  /// so real-time texts always take strict priority over historical backfill.
  func waitForLivePriority() async {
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
}

extension RelayService {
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
      "Contacts sync\(effectiveDryRun ? " [DRY-RUN]" : ""): \(report.appendedCount) appended, "
        + "\(report.createdCount) created, \(report.skippedCount) skipped"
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

  func emit(_ level: RelayActivityEvent.Level, _ summary: String) {
    onEvent?(RelayActivityEvent(level: level, summary: summary))
  }
}
