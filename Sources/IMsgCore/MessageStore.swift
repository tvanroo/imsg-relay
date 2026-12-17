import Foundation
import SQLite

#if os(Linux)
  import SQLiteSwiftCSQLite
#else
  import SQLite3
#endif

public final class MessageStore: @unchecked Sendable {
  public static let appleEpochOffset: TimeInterval = 978_307_200

  public static var defaultPath: String {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    return NSString(string: home).appendingPathComponent("Library/Messages/chat.db")
  }

  public let path: String

  private let connection: Connection
  private let queue: DispatchQueue
  private let queueKey = DispatchSpecificKey<Void>()
  let schema: MessageStoreSchema

  public convenience init(path: String = MessageStore.defaultPath) throws {
    try self.init(path: path, readDeadline: nil)
  }

  package init(path: String, readDeadline: ContinuousClock.Instant?) throws {
    let normalized = NSString(string: path).expandingTildeInPath
    self.path = normalized
    self.queue = DispatchQueue(label: "imsg.db", qos: .userInitiated)
    self.queue.setSpecific(key: queueKey, value: ())
    do {
      let uri = URL(fileURLWithPath: normalized).absoluteString
      let location = Connection.Location.uri(uri, parameters: [.mode(.readOnly)])
      self.connection = try Connection(location, readonly: true)
      self.connection.busyTimeout = 5
      try registerMessageSearch(in: self.connection)
      let db = self.connection
      if let readDeadline {
        self.schema = try Self.bounded(db, until: readDeadline) {
          try MessageStoreSchema(connection: db)
        }
      } else {
        self.schema = try MessageStoreSchema(connection: db)
      }
    } catch {
      throw MessageStore.enhance(error: error, path: normalized)
    }
  }

  init(
    connection: Connection,
    path: String,
    hasAttributedBody: Bool? = nil,
    hasReactionColumns: Bool? = nil,
    hasThreadOriginatorGUIDColumn: Bool? = nil,
    hasThreadOriginatorPartColumn: Bool? = nil,
    hasDestinationCallerID: Bool? = nil,
    hasAudioMessageColumn: Bool? = nil,
    hasAttachmentUserInfo: Bool? = nil,
    hasBalloonBundleIDColumn: Bool? = nil,
    hasChatMessageJoinMessageDateColumn: Bool? = nil,
    hasChatAccountIDColumn: Bool? = nil,
    hasChatAccountLoginColumn: Bool? = nil,
    hasChatLastAddressedHandleColumn: Bool? = nil,
    hasIsReadColumn: Bool? = nil,
    hasDateReadColumn: Bool? = nil
  ) throws {
    self.path = path
    self.queue = DispatchQueue(label: "imsg.db.test", qos: .userInitiated)
    self.queue.setSpecific(key: queueKey, value: ())
    self.connection = connection
    self.connection.busyTimeout = 5
    try registerMessageSearch(in: self.connection)
    self.schema = MessageStoreSchema(
      base: try MessageStoreSchema(connection: connection),
      hasAttributedBody: hasAttributedBody,
      hasReactionColumns: hasReactionColumns,
      hasThreadOriginatorGUIDColumn: hasThreadOriginatorGUIDColumn,
      hasThreadOriginatorPartColumn: hasThreadOriginatorPartColumn,
      hasDestinationCallerID: hasDestinationCallerID,
      hasAudioMessageColumn: hasAudioMessageColumn,
      hasAttachmentUserInfo: hasAttachmentUserInfo,
      hasBalloonBundleIDColumn: hasBalloonBundleIDColumn,
      hasChatMessageJoinMessageDateColumn: hasChatMessageJoinMessageDateColumn,
      hasChatAccountIDColumn: hasChatAccountIDColumn,
      hasChatAccountLoginColumn: hasChatAccountLoginColumn,
      hasChatLastAddressedHandleColumn: hasChatLastAddressedHandleColumn,
      hasIsReadColumn: hasIsReadColumn,
      hasDateReadColumn: hasDateReadColumn
    )
  }

  private final class ReadBudget {
    let deadline: ContinuousClock.Instant
    init(_ deadline: ContinuousClock.Instant) { self.deadline = deadline }

    func check() throws {
      try Task.checkCancellation()
      guard ContinuousClock.now < deadline else { throw ReadLimit.exceeded }
    }
  }

  private enum ReadLimit: Error { case exceeded, nested }
  private var boundedReadActive = false

  // Install the progress handler only while the owning queue is held. Nested
  // MessageStore queries run on this queue and share one work deadline.
  package func withReadDeadline<T>(_ deadline: ContinuousClock.Instant, _ read: () throws -> T)
    throws -> T
  {
    try withConnection { db in
      guard !boundedReadActive else { throw ReadLimit.nested }
      boundedReadActive = true
      defer { boundedReadActive = false }
      return try Self.bounded(db, until: deadline, read)
    }
  }

  private static func bounded<T>(
    _ db: Connection, until deadline: ContinuousClock.Instant, _ read: () throws -> T
  ) throws -> T {
    let budget = ReadBudget(deadline)
    try budget.check()
    let previous = db.busyTimeout
    db.busyTimeout = min(previous, 0.025)
    sqlite3_progress_handler(
      db.handle, 500,
      { context in
        guard let context else { return 1 }
        let limit = Unmanaged<ReadBudget>.fromOpaque(context).takeUnretainedValue()
        return Task.isCancelled || ContinuousClock.now >= limit.deadline ? 1 : 0
      }, Unmanaged.passUnretained(budget).toOpaque())
    defer {
      sqlite3_progress_handler(db.handle, 0, nil, nil)
      db.busyTimeout = previous
      withExtendedLifetime(budget) {}
    }
    let result = try read()
    try budget.check()
    return result
  }

  func withConnection<T>(_ block: (Connection) throws -> T) throws -> T {
    if DispatchQueue.getSpecific(key: queueKey) != nil {
      return try block(connection)
    }
    return try queue.sync {
      try block(connection)
    }
  }
}

struct URLBalloonDedupeState: Sendable {
  private struct Entry: Sendable {
    let rowID: Int64
    let date: Date
  }

  private static let duplicateWindow: TimeInterval = 90
  private static let retention: TimeInterval = 10 * 60

  private var entries: [String: Entry] = [:]

  mutating func shouldSkip(_ message: Message) -> Bool {
    guard !message.text.isEmpty else { return false }

    prune(referenceDate: message.date)

    let key =
      "\(message.chatID)|\(message.isFromMe ? 1 : 0)|\(message.sender)|\(message.text)"
    let current = Entry(rowID: message.rowID, date: message.date)
    guard let previous = entries[key] else {
      entries[key] = current
      return false
    }

    entries[key] = current
    if message.rowID <= previous.rowID {
      return true
    }
    return message.date.timeIntervalSince(previous.date) <= Self.duplicateWindow
  }

  private mutating func prune(referenceDate: Date) {
    guard !entries.isEmpty else { return }
    let cutoff = referenceDate.addingTimeInterval(-Self.retention)
    entries = entries.filter { $0.value.date >= cutoff }
  }
}

extension MessageStore {
  public var supportsReactions: Bool { schema.hasReactionColumns }

  public var supportsReplyContext: Bool {
    schema.hasReplyToGUIDColumn || schema.hasThreadOriginatorGUIDColumn
  }

  public var supportsRoutingMetadata: Bool {
    schema.hasDestinationCallerID || schema.hasChatAccountIDColumn
      || schema.hasChatAccountLoginColumn || schema.hasChatLastAddressedHandleColumn
  }

  public var supportsBalloonPayloads: Bool {
    schema.hasBalloonBundleIDColumn
      && (schema.hasPayloadDataColumn || schema.hasMessageSummaryInfoColumn)
  }
}

extension String {
  var nilIfEmpty: String? {
    isEmpty ? nil : self
  }
}
