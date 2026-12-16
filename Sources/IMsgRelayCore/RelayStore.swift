import Foundation
import SQLite

public struct ThreadStateRecord: Sendable, Equatable {
  public let chatIdentifier: String
  public let currentGmailThreadID: String
  public let lastRFCMessageID: String
  public let messageCount: Int
  public let partNumber: Int
  public let subjectBase: String
  public let firstMessageAt: Date
  public let updatedAt: Date

  public init(
    chatIdentifier: String,
    currentGmailThreadID: String,
    lastRFCMessageID: String,
    messageCount: Int,
    partNumber: Int,
    subjectBase: String,
    firstMessageAt: Date,
    updatedAt: Date
  ) {
    self.chatIdentifier = chatIdentifier
    self.currentGmailThreadID = currentGmailThreadID
    self.lastRFCMessageID = lastRFCMessageID
    self.messageCount = messageCount
    self.partNumber = partNumber
    self.subjectBase = subjectBase
    self.firstMessageAt = firstMessageAt
    self.updatedAt = updatedAt
  }
}

public struct CachedRecapMessage: Sendable, Equatable {
  public let sentAt: Date
  public let senderLabel: String
  public let bodyPreview: String

  public init(sentAt: Date, senderLabel: String, bodyPreview: String) {
    self.sentAt = sentAt
    self.senderLabel = senderLabel
    self.bodyPreview = bodyPreview
  }
}

public struct SyncedContactRecord: Sendable, Equatable {
  public let handleNormalized: String
  public let googleResourceName: String
  public let fingerprintHash: String
  public let lastSyncedAt: Date
}

public struct RelayStatsSnapshot: Sendable, Equatable {
  public let totalRelayedMessages: Int
  public let trackedThreads: Int
  public let syncedContacts: Int
  public let lastRowID: Int64
  public let lastRelayedAt: Date?
}

public struct BackfillJobState: Codable, Sendable, Equatable {
  public var sinceDate: Date
  public var startedAt: Date
  public var lastUpdatedAt: Date
  public var consecutiveUncleanStarts: Int
  public var cleanlyInterrupted: Bool
  public var scannedMessages: Int
  public var relayedEmails: Int
  public var skippedMessages: Int

  public init(
    sinceDate: Date,
    startedAt: Date = Date(),
    lastUpdatedAt: Date = Date(),
    consecutiveUncleanStarts: Int = 0,
    cleanlyInterrupted: Bool = false,
    scannedMessages: Int = 0,
    relayedEmails: Int = 0,
    skippedMessages: Int = 0
  ) {
    self.sinceDate = sinceDate
    self.startedAt = startedAt
    self.lastUpdatedAt = lastUpdatedAt
    self.consecutiveUncleanStarts = consecutiveUncleanStarts
    self.cleanlyInterrupted = cleanlyInterrupted
    self.scannedMessages = scannedMessages
    self.relayedEmails = relayedEmails
    self.skippedMessages = skippedMessages
  }

  /// Allows auto-resume after clean interruptions (sleep, reboot, update/restart)
  /// or a single unexpected exit, but halts if 2+ consecutive unclean crashes occur.
  public var shouldAutoResume: Bool {
    cleanlyInterrupted || consecutiveUncleanStarts < 2
  }
}

public final class RelayStore: @unchecked Sendable {
  private let db: Connection
  private let queue = DispatchQueue(label: "com.imsg-relay.state-store")

  public init(path: String = RelayPaths.stateDatabase.path) throws {
    if path != ":memory:" {
      let url = URL(fileURLWithPath: path)
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true
      )
    }
    self.db = try Connection(path)
    self.db.busyTimeout = 5
    try migrate()
  }

  private func migrate() throws {
    try queue.sync {
      try db.execute(
        """
        PRAGMA journal_mode = WAL;

        CREATE TABLE IF NOT EXISTS relayed_messages (
          message_guid TEXT PRIMARY KEY,
          chat_id INTEGER NOT NULL,
          rowid INTEGER NOT NULL,
          gmail_message_id TEXT NOT NULL,
          gmail_thread_id TEXT NOT NULL,
          relayed_at REAL NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_relayed_messages_rowid ON relayed_messages(rowid);

        CREATE TABLE IF NOT EXISTS thread_state (
          chat_identifier TEXT PRIMARY KEY,
          current_gmail_thread_id TEXT NOT NULL,
          last_rfc_message_id TEXT NOT NULL,
          message_count INTEGER NOT NULL,
          part_number INTEGER NOT NULL,
          subject_base TEXT NOT NULL,
          first_message_at REAL NOT NULL,
          updated_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS recent_messages_cache (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          chat_identifier TEXT NOT NULL,
          sent_at REAL NOT NULL,
          sender_label TEXT NOT NULL,
          body_preview TEXT NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_recent_messages_chat ON recent_messages_cache(chat_identifier, id DESC);

        CREATE TABLE IF NOT EXISTS synced_contacts (
          handle_normalized TEXT PRIMARY KEY,
          google_resource_name TEXT NOT NULL,
          fingerprint_hash TEXT NOT NULL,
          last_synced_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS relay_checkpoint (
          key TEXT PRIMARY KEY,
          value TEXT NOT NULL
        );
        """)
    }
  }

  // MARK: - Deduplication

  public func isMessageRelayed(guid: String) throws -> Bool {
    guard !guid.isEmpty else { return false }
    return try queue.sync {
      let count =
        try db.scalar(
          "SELECT COUNT(1) FROM relayed_messages WHERE message_guid = ?", guid) as? Int64 ?? 0
      return count > 0
    }
  }

  public func recordRelayedMessages(
    guids: [String],
    chatID: Int64,
    maxRowID: Int64,
    gmailMessageID: String,
    gmailThreadID: String,
    relayedAt: Date = Date()
  ) throws {
    try queue.sync {
      try db.transaction {
        let stmt = try db.prepare(
          """
          INSERT OR REPLACE INTO relayed_messages
            (message_guid, chat_id, rowid, gmail_message_id, gmail_thread_id, relayed_at)
          VALUES (?, ?, ?, ?, ?, ?)
          """)
        for guid in guids where !guid.isEmpty {
          try stmt.run(
            guid, chatID, maxRowID, gmailMessageID, gmailThreadID, relayedAt.timeIntervalSince1970)
        }
      }
    }
  }

  // MARK: - Thread State & Rollover

  public func threadState(for chatIdentifier: String) throws -> ThreadStateRecord? {
    try queue.sync {
      let rows = try db.prepare(
        """
        SELECT chat_identifier, current_gmail_thread_id, last_rfc_message_id,
               message_count, part_number, subject_base, first_message_at, updated_at
        FROM thread_state WHERE chat_identifier = ? LIMIT 1
        """,
        chatIdentifier
      )
      for row in rows {
        return ThreadStateRecord(
          chatIdentifier: row[0] as? String ?? chatIdentifier,
          currentGmailThreadID: row[1] as? String ?? "",
          lastRFCMessageID: row[2] as? String ?? "",
          messageCount: Int(row[3] as? Int64 ?? 0),
          partNumber: Int(row[4] as? Int64 ?? 1),
          subjectBase: row[5] as? String ?? "",
          firstMessageAt: Date(timeIntervalSince1970: row[6] as? Double ?? 0),
          updatedAt: Date(timeIntervalSince1970: row[7] as? Double ?? 0)
        )
      }
      return nil
    }
  }

  public func upsertThreadState(_ state: ThreadStateRecord) throws {
    try queue.sync {
      _ = try db.run(
        """
        INSERT OR REPLACE INTO thread_state
          (chat_identifier, current_gmail_thread_id, last_rfc_message_id,
           message_count, part_number, subject_base, first_message_at, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        """,
        state.chatIdentifier,
        state.currentGmailThreadID,
        state.lastRFCMessageID,
        Int64(state.messageCount),
        Int64(state.partNumber),
        state.subjectBase,
        state.firstMessageAt.timeIntervalSince1970,
        state.updatedAt.timeIntervalSince1970
      )
    }
  }

  // MARK: - Recent Message Recap Cache

  public func appendRecapMessages(
    chatIdentifier: String,
    messages: [CachedRecapMessage],
    keepLimit: Int = 30
  ) throws {
    guard !messages.isEmpty else { return }
    try queue.sync {
      try db.transaction {
        let insert = try db.prepare(
          """
          INSERT INTO recent_messages_cache (chat_identifier, sent_at, sender_label, body_preview)
          VALUES (?, ?, ?, ?)
          """)
        for msg in messages {
          try insert.run(
            chatIdentifier, msg.sentAt.timeIntervalSince1970, msg.senderLabel, msg.bodyPreview)
        }
        try db.run(
          """
          DELETE FROM recent_messages_cache
          WHERE chat_identifier = ?
            AND id NOT IN (
              SELECT id FROM recent_messages_cache
              WHERE chat_identifier = ?
              ORDER BY id DESC
              LIMIT ?
            )
          """,
          chatIdentifier, chatIdentifier, Int64(max(1, keepLimit))
        )
      }
    }
  }

  public func recentRecapMessages(chatIdentifier: String, limit: Int) throws -> [CachedRecapMessage]
  {
    try queue.sync {
      let rows = try db.prepare(
        """
        SELECT sent_at, sender_label, body_preview
        FROM recent_messages_cache
        WHERE chat_identifier = ?
        ORDER BY id DESC
        LIMIT ?
        """,
        chatIdentifier, Int64(max(1, limit))
      )
      var result: [CachedRecapMessage] = []
      for row in rows {
        result.append(
          CachedRecapMessage(
            sentAt: Date(timeIntervalSince1970: row[0] as? Double ?? 0),
            senderLabel: row[1] as? String ?? "",
            bodyPreview: row[2] as? String ?? ""
          ))
      }
      return result.reversed()
    }
  }

  // MARK: - Synced Contacts

  public func syncedContact(for normalizedHandle: String) throws -> SyncedContactRecord? {
    try queue.sync {
      let rows = try db.prepare(
        """
        SELECT handle_normalized, google_resource_name, fingerprint_hash, last_synced_at
        FROM synced_contacts WHERE handle_normalized = ? LIMIT 1
        """,
        normalizedHandle
      )
      for row in rows {
        return SyncedContactRecord(
          handleNormalized: row[0] as? String ?? normalizedHandle,
          googleResourceName: row[1] as? String ?? "",
          fingerprintHash: row[2] as? String ?? "",
          lastSyncedAt: Date(timeIntervalSince1970: row[3] as? Double ?? 0)
        )
      }
      return nil
    }
  }

  public func upsertSyncedContact(
    handleNormalized: String,
    googleResourceName: String,
    fingerprintHash: String,
    syncedAt: Date = Date()
  ) throws {
    try queue.sync {
      _ = try db.run(
        """
        INSERT OR REPLACE INTO synced_contacts
          (handle_normalized, google_resource_name, fingerprint_hash, last_synced_at)
        VALUES (?, ?, ?, ?)
        """,
        handleNormalized,
        googleResourceName,
        fingerprintHash,
        syncedAt.timeIntervalSince1970
      )
    }
  }
}

extension RelayStore {
  // MARK: - Checkpoints & Stats

  public func checkpoint(for key: String) throws -> String? {
    try queue.sync {
      try db.scalar("SELECT value FROM relay_checkpoint WHERE key = ?", key) as? String
    }
  }

  public func setCheckpoint(_ value: String, for key: String) throws {
    try queue.sync {
      _ = try db.run(
        "INSERT OR REPLACE INTO relay_checkpoint (key, value) VALUES (?, ?)",
        key, value
      )
    }
  }

  public func lastProcessedRowID() throws -> Int64? {
    guard let str = try checkpoint(for: "last_rowid") else { return nil }
    return Int64(str)
  }

  public func setLastProcessedRowID(_ rowID: Int64) throws {
    try setCheckpoint(String(rowID), for: "last_rowid")
  }

  // MARK: - Resumable Backfill Job State

  private static let backfillJobKey = "active_backfill_job"

  public func activeBackfillJob() throws -> BackfillJobState? {
    guard let json = try checkpoint(for: Self.backfillJobKey),
      let data = json.data(using: .utf8)
    else {
      return nil
    }
    return try JSONDecoder().decode(BackfillJobState.self, from: data)
  }

  public func saveActiveBackfillJob(_ job: BackfillJobState) throws {
    let data = try JSONEncoder().encode(job)
    if let json = String(data: data, encoding: .utf8) {
      try setCheckpoint(json, for: Self.backfillJobKey)
    }
  }

  public func clearActiveBackfillJob() throws {
    try queue.sync {
      _ = try db.run("DELETE FROM relay_checkpoint WHERE key = ?", Self.backfillJobKey)
    }
  }

  public func markActiveBackfillCleanlyInterrupted() throws {
    guard var job = try activeBackfillJob() else { return }
    job.cleanlyInterrupted = true
    job.consecutiveUncleanStarts = 0
    job.lastUpdatedAt = Date()
    try saveActiveBackfillJob(job)
  }

  public func statsSnapshot() throws -> RelayStatsSnapshot {
    try queue.sync {
      let totalMessages = Int(
        try db.scalar("SELECT COUNT(1) FROM relayed_messages") as? Int64 ?? 0)
      let trackedThreads = Int(
        try db.scalar("SELECT COUNT(1) FROM thread_state") as? Int64 ?? 0)
      let syncedContacts = Int(
        try db.scalar("SELECT COUNT(1) FROM synced_contacts") as? Int64 ?? 0)
      let lastRowStr =
        try db.scalar("SELECT value FROM relay_checkpoint WHERE key = 'last_rowid'") as? String
      let lastRowID = lastRowStr.flatMap(Int64.init) ?? 0
      let maxRelayed =
        try db.scalar("SELECT MAX(relayed_at) FROM relayed_messages") as? Double
      return RelayStatsSnapshot(
        totalRelayedMessages: totalMessages,
        trackedThreads: trackedThreads,
        syncedContacts: syncedContacts,
        lastRowID: lastRowID,
        lastRelayedAt: maxRelayed.map { Date(timeIntervalSince1970: $0) }
      )
    }
  }
}
