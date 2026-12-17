#if os(macOS)
  import CryptoKit
  import Foundation
  import RelayCore
  import SQLite3

  /// Indexed by device-keyed opaque digests only. The payload, including the source locator,
  /// is encrypted and authenticated for its row. DELETE journaling avoids persistent WAL copies.
  final class VoicemailCache {
    private static let payloadSize = 28...524288
    let db: OpaquePointer
    let key: SymmetricKey
    let version: String
    let membershipOnly: Bool

    init(directory: URL, key: SymmetricKey, version: String, membershipOnly: Bool = false) throws {
      var folder = directory
      let file = directory.appendingPathComponent("voicemail-transcripts.sqlite")
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
      let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
      guard fd >= 0 else { throw ReaderError.denied }
      defer { close(fd) }
      var options = URLResourceValues()
      options.isExcludedFromBackup = true
      try folder.setResourceValues(options)
      guard fchmod(fd, 0o700) == 0 else { throw ReaderError.denied }
      let descriptor = open(file.path, O_RDWR | O_CREAT | O_NOFOLLOW_ANY | O_CLOEXEC, 0o600)
      guard descriptor >= 0 else { throw ReaderError.denied }

      var metadata = stat()
      guard fstat(descriptor, &metadata) == 0, metadata.st_nlink == 1, metadata.st_uid == getuid(),
        (metadata.st_mode & S_IFMT) == S_IFREG, fchmod(descriptor, 0o600) == 0
      else {
        close(descriptor)
        throw ReaderError.denied
      }
      close(descriptor)
      var handle: OpaquePointer?
      guard
        sqlite3_open_v2(
          file.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW,
          nil) == SQLITE_OK,
        let handle
      else {
        sqlite3_close(handle)
        throw ReaderError.unavailable
      }
      db = handle
      self.key = key
      self.version = version
      self.membershipOnly = membershipOnly
      sqlite3_busy_timeout(handle, 25)
      let schema = """
        PRAGMA trusted_schema=OFF;
        PRAGMA secure_delete=ON;
        PRAGMA journal_mode=DELETE;
        PRAGMA temp_store=MEMORY;
        CREATE TABLE IF NOT EXISTS jobs (
          id TEXT PRIMARY KEY, fingerprint TEXT NOT NULL, state INTEGER NOT NULL,
          available INTEGER NOT NULL, priority INTEGER NOT NULL, created INTEGER NOT NULL,
          generation INTEGER NOT NULL, payload BLOB NOT NULL);
        CREATE INDEX IF NOT EXISTS queue ON jobs(state, priority DESC, created DESC);
        """
      guard sqlite3_exec(handle, schema, nil, nil, nil) == SQLITE_OK else {
        throw ReaderError.unavailable
      }
    }

    deinit { sqlite3_close(db) }

    struct Job: Codable, Sendable {
      let id: String
      let fingerprint: String
      var transcript: String?
      var attempts = 0
      var updated = Date()
    }

    func reference(_ source: String) -> String {
      Data(HMAC<SHA256>.authenticationCode(for: Data(source.utf8), using: key))
        .base64EncodedString()
    }

    func stamp(_ item: LocalVoicemail) -> String? {
      item.fingerprint.map { reference("\(version)|auto|\($0)") }
    }

    @discardableResult
    func sql(
      _ statement: String, _ args: [String] = [], payload: Data? = nil,
      row: ((OpaquePointer) throws -> Void)? = nil
    ) throws -> Int {
      var cursor: OpaquePointer?
      guard sqlite3_prepare_v2(db, statement, -1, &cursor, nil) == SQLITE_OK, let cursor else {
        throw ReaderError.unavailable
      }
      defer { sqlite3_finalize(cursor) }
      let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
      for (index, arg) in args.enumerated() {
        guard sqlite3_bind_text(cursor, Int32(index + 1), arg, -1, copy) == SQLITE_OK else {
          throw ReaderError.invalid
        }
      }
      if let payload {
        let result = payload.withUnsafeBytes {
          sqlite3_bind_blob(cursor, Int32(args.count + 1), $0.baseAddress, Int32($0.count), copy)
        }
        guard result == SQLITE_OK else { throw ReaderError.invalid }
      }
      while true {
        switch sqlite3_step(cursor) {
        case SQLITE_ROW: try row?(cursor)
        case SQLITE_DONE: return Int(sqlite3_changes(db))
        default: throw ReaderError.unavailable
        }
      }
    }

    func encode(_ job: Job) throws -> Data {
      let context = Data("\(reference(job.id))|\(job.fingerprint)".utf8)
      guard
        let data = try AES.GCM.seal(JSONEncoder().encode(job), using: key, authenticating: context)
          .combined
      else {
        throw ReaderError.invalid
      }
      return data
    }

    // A bad payload cannot supply a source locator. Only observe(), with a fresh
    // source row and a matching device-keyed ID, can rebuild a damaged job.
    private func decodedJob(_ cursor: OpaquePointer) throws -> Job? {
      guard sqlite3_column_type(cursor, 0) == SQLITE_TEXT,
        sqlite3_column_type(cursor, 1) == SQLITE_TEXT,
        sqlite3_column_type(cursor, 2) == SQLITE_BLOB,
        sqlite3_column_type(cursor, 3) == SQLITE_INTEGER,
        sqlite3_column_bytes(cursor, 0) == 44, sqlite3_column_bytes(cursor, 1) == 44
      else { return nil }
      let count = Int(sqlite3_column_bytes(cursor, 2))
      guard Self.payloadSize.contains(count) else { return nil }
      guard let rowID = sqlite3_column_text(cursor, 0),
        let fingerprint = sqlite3_column_text(cursor, 1),
        let bytes = sqlite3_column_blob(cursor, 2)
      else { throw ReaderError.unavailable }
      let id = String(cString: rowID)
      let stamp = String(cString: fingerprint)
      do {
        let box = try AES.GCM.SealedBox(combined: Data(bytes: bytes, count: count))
        let data = try AES.GCM.open(
          box, using: key, authenticating: Data("\(id)|\(stamp)".utf8))
        let job = try JSONDecoder().decode(Job.self, from: data)
        guard reference(job.id) == id, job.fingerprint == stamp, (0...6).contains(job.attempts)
        else { return nil }
        let state = sqlite3_column_int64(cursor, 3)
        if let text = job.transcript {
          guard state == 1, job.attempts < 6, !text.isEmpty else { return nil }
        } else if state != (job.attempts < 6 ? 0 : 2) {
          return nil
        }
        return job
      } catch CryptoKitError.authenticationFailure {
        return nil
      } catch is DecodingError {
        return nil
      }
    }

    func fetch(_ filter: String, _ args: [String]) throws -> Job? {
      // Exact-ID lookups match at most one row. For the ordered work queue,
      // skip a damaged head until the next reconciliation. Keep lookahead
      // bounded and avoid loading additional payloads on a healthy read.
      for offset in 0..<8 {
        var found = false
        var job: Job?
        try sql(
          "SELECT id,fingerprint,payload,state FROM jobs WHERE \(filter) LIMIT 1 OFFSET \(offset)",
          args
        ) { cursor in
          found = true
          job = try self.decodedJob(cursor)
        }
        if !found || job != nil { return job }
      }
      return nil
    }

    func observe(_ item: LocalVoicemail, generation: Int64, since: Date) throws {
      let id = reference(item.id)
      // When the installed app lacks the model, retain existing rows only while their
      // source remains eligible. The original model must verify the stamp on return.
      if membershipOnly {
        try sql("UPDATE jobs SET generation=? WHERE id=?", [String(generation), id])
        return
      }
      guard let stamp = stamp(item) else {
        try sql("DELETE FROM jobs WHERE id=?", [id])
        return
      }
      if try fetch("id=? AND fingerprint=?", [id, stamp]) != nil {
        try sql(
          "UPDATE jobs SET generation=? WHERE id=? AND fingerprint=?",
          [String(generation), id, stamp])
        return
      }
      let priority = item.date >= since ? 2 : (item.appleText == nil ? 1 : 0)
      try sql(
        "INSERT OR REPLACE INTO jobs VALUES(?,?,0,0,?,?,?,?)",
        [
          id, stamp, String(priority), String(Int(item.date.timeIntervalSince1970)),
          String(generation),
        ],
        payload: encode(Job(id: item.id, fingerprint: stamp)))
    }

    func complete(_ job: Job, text: String?, now: Date) throws {
      var updated = job
      updated.updated = now
      updated.transcript = text
      // JSON escaping and sealing can expand text beyond the cache read limit.
      // Never commit an unreadable success that a later scan would requeue.
      let encoded = try text.map { _ in try encode(updated) }
      let payload: Data
      let state: String
      if let encoded, Self.payloadSize.contains(encoded.count) {
        payload = encoded
        state = "1"
      } else {
        updated.transcript = nil
        updated.attempts += 1
        payload = try encode(updated)
        state = updated.attempts < 6 ? "0" : "2"
      }
      let retry = now.addingTimeInterval(30 * pow(2, Double(updated.attempts)))
      try sql(
        "UPDATE jobs SET state=?1,available=?2,payload=?5 WHERE id=?3 AND fingerprint=?4 AND state=0",
        [state, String(Int(retry.timeIntervalSince1970)), reference(job.id), job.fingerprint],
        payload: payload)
    }
  }

  /// All cache access is serialized. Reads cannot create a database, request a key or enqueue work.
  public final class VoicemailTranscripts: @unchecked Sendable {
    public static let shared = VoicemailTranscripts()
    public static let activationKey = "voicemail.transcription.activated"
    private let lock = NSLock()
    private var cache: VoicemailCache?
    public enum Availability: Sendable {
      case automatic, unsupported, clearing
    }
    private var availability = Availability.automatic

    public init() {}

    public func setAvailability(_ value: Availability) {
      lock.withLock { availability = value }
    }

    func enable(_ store: VoicemailCache) { lock.withLock { cache = store } }
    func withCache<T>(_ operation: (VoicemailCache) throws -> T) throws -> T {
      try lock.withLock {
        guard let cache else { throw ReaderError.denied }
        return try operation(cache)
      }
    }
    func clear() throws {
      try lock.withLock {
        defer { cache = nil }
        try cache?.sql("DELETE FROM jobs")
      }
    }

    public static func redact(_ text: String) -> String? {
      guard text.utf8.count <= 262144 else { return nil }
      let cleaned = ReaderPrivacy.clean(text)
      guard cleaned.rangeOfCharacter(from: .alphanumerics) != nil else { return nil }
      return cleaned
    }

    public func archiveLookup(for item: LocalVoicemail) -> (
      whisper: String?, pending: Bool, withholdAudio: Bool
    ) {
      lock.withLock {
        switch availability {
        case .unsupported: return (nil, false, true)
        case .clearing: return (nil, true, true)
        case .automatic: break
        }
        guard let cache else {
          let waiting =
            self === Self.shared && UserDefaults.standard.object(forKey: Self.activationKey) is Date
          return (nil, waiting, waiting)
        }
        guard let stamp = cache.stamp(item) else { return (nil, false, true) }
        do {
          guard
            let job = try cache.fetch("id=? AND fingerprint=?", [cache.reference(item.id), stamp])
          else {
            return (nil, true, true)
          }
          let safe = job.transcript.flatMap(Self.redact)
          return (safe, job.transcript == nil && job.attempts < 6, safe == nil)
        } catch { return (nil, true, true) }
      }
    }

    public func lookup(for item: LocalVoicemail) -> (whisper: String?, pending: Bool) {
      let result = archiveLookup(for: item)
      return (result.whisper, result.pending)
    }

    public func text(for item: LocalVoicemail) -> String? {
      let result = lookup(for: item)
      var parts: [String] = []
      if let whisper = result.whisper {
        parts.append("Whisper\n\(whisper.prefix(3000))")
      } else if result.pending {
        parts.append("Whisper transcription pending")
      }
      if let apple = item.appleText.flatMap(Self.redact) {
        parts.append("Apple\n\(apple.prefix(3000))")
      }
      return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }
  }
#endif
