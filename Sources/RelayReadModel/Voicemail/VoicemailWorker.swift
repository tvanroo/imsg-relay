#if os(macOS)
  import CryptoKit
  import Foundation
  import RelayCore
  import SQLite3

  public actor VoicemailWorker {
    public typealias Recognizer = @Sendable (LocalVoicemail) async throws -> String
    public struct Progress: Sendable {
      public let total: Int
      public let completed: Int
      public let failed: Int
      public let hasDueWork: Bool
    }

    private let source: VoicemailSource
    private let transcripts: VoicemailTranscripts
    private let recognize: Recognizer
    private let enabledAt: Date
    private var active: (job: VoicemailCache.Job, task: Task<String, Error>)?
    private var paused = false
    private var stopped = false
    private var cursor: Int64?
    private var generation = Int64.random(in: 1...Int64.max)
    private var snapshot: String?

    public init(
      source: VoicemailSource = .live, transcripts: VoicemailTranscripts = .shared, enabledAt: Date,
      version: String, recognize: @escaping Recognizer
    ) throws {
      let store = try VoicemailCache(
        directory: RelayCorePaths.appSupportDirectory.appendingPathComponent("Voicemail"),
        key: VoicemailKey.deviceKey(purpose: "transcripts"), version: version)
      self.source = source
      self.transcripts = transcripts
      self.enabledAt = enabledAt
      self.recognize = recognize
      transcripts.enable(store)
    }

    init(
      source: VoicemailSource, transcripts: VoicemailTranscripts, enabledAt: Date,
      recognize: @escaping Recognizer
    ) {
      self.source = source
      self.transcripts = transcripts
      self.enabledAt = enabledAt
      self.recognize = recognize
    }

    public func progress(now: Date = Date()) throws -> Progress {
      try transcripts.withCache { store in
        var count = 0
        var completed = 0
        var failed = 0
        var due = false
        try store.sql(
          "SELECT count(*),sum(state),sum(state=2),max(state=0 AND available<=?) FROM jobs",
          [String(Int(now.timeIntervalSince1970))]
        ) { row in
          due = sqlite3_column_int64(row, 3) == 1
          count = Int(sqlite3_column_int64(row, 0))
          failed = Int(sqlite3_column_int64(row, 2))
          completed = Int(sqlite3_column_int64(row, 1)) - (failed * 2)
        }
        return Progress(total: count, completed: completed, failed: failed, hasDueWork: due)
      }
    }

    public func setPaused(_ value: Bool) {
      paused = value
      if value { active?.task.cancel() }
    }

    /// Handles interrupted opt-outs, including a missing model or unavailable Keychain.
    public static func clearLocalData() throws {
      let folder = RelayCorePaths.appSupportDirectory.appendingPathComponent("Voicemail")
      let file = folder.appendingPathComponent("voicemail-transcripts.sqlite")
      guard folder.standardizedFileURL.path == folder.resolvingSymlinksInPath().path else {
        throw ReaderError.denied
      }
      for suffix in ["-journal", "-wal", "-shm", ""] {
        let path = file.path + suffix
        guard unlink(path) == 0 || errno == ENOENT else { throw ReaderError.denied }
      }
    }

    public func stop() throws {
      stopped = true
      active?.task.cancel()
      try transcripts.clear()
    }

    public func retry() throws {
      guard !stopped else { throw ReaderError.denied }
      try transcripts.withCache { store in
        try store.sql("DELETE FROM jobs WHERE state=2")
        cursor = nil
      }
    }

    /// A cursor only advances across a stable snapshot. An interruption cannot be mistaken
    /// for an empty inbox. An explicit deletion invalidates the in-flight worker separately.
    @discardableResult
    public func reconcile() throws -> Bool {
      guard !stopped else { throw ReaderError.denied }
      let urls = [source.database]
      let before = try ReaderPrivacy.snapshot(urls)
      if let active {
        do {
          if try !current(active.job) { active.task.cancel() }
        } catch {
          active.task.cancel()
          throw error
        }
      }
      if cursor == nil || snapshot != before {
        generation = Int64.random(in: 1...Int64.max)
        cursor = nil
        snapshot = before
      }
      let batch = try source.page(cursor: cursor)
      guard try ReaderPrivacy.snapshot(urls) == before else {
        cursor = nil
        return true
      }
      try transcripts.withCache { store in
        try store.sql("BEGIN IMMEDIATE")
        do {
          for item in batch.items {
            try store.observe(item, generation: generation, since: enabledAt)
          }
          if batch.next == nil {
            try store.sql("DELETE FROM jobs WHERE generation <> ?", [String(generation)])
          }
          try store.sql("COMMIT")
        } catch {
          _ = try? store.sql("ROLLBACK")
          throw error
        }
      }
      cursor = batch.next
      return batch.next != nil
    }

    private func current(_ job: VoicemailCache.Job) throws -> Bool {
      let fresh = try source.entry(id: job.id)
      return try transcripts.withCache { store in
        guard let fresh, store.stamp(fresh) == job.fingerprint else {
          try store.sql(
            "DELETE FROM jobs WHERE id=? AND fingerprint=?",
            [store.reference(job.id), job.fingerprint])
          return false
        }
        return true
      }
    }

    /// Only a background owner calls this. A stalled or cancelled job remains resumable.
    public func processOne(now: Date = Date()) async throws -> Bool {
      guard !stopped, !paused, active == nil, !Task.isCancelled else { return false }
      let next = try transcripts.withCache {
        try $0.fetch(
          "state=0 AND available<=? ORDER BY priority DESC, created DESC",
          [String(Int(now.timeIntervalSince1970))])
      }
      guard let job = next else { return false }
      guard let item = try source.entry(id: job.id),
        try transcripts.withCache({ $0.stamp(item) == job.fingerprint })
      else {
        _ = try current(job)
        return true
      }
      let task = Task.detached(priority: .utility) { [recognize] in
        try Task.checkCancellation()
        return try await recognize(item)
      }
      active = (job, task)
      defer { active = nil }
      let result = await withTaskCancellationHandler {
        await task.result
      } onCancel: {
        task.cancel()
      }
      guard !paused, !stopped, !task.isCancelled, !Task.isCancelled, try current(job) else {
        return false
      }
      let transcript = try? result.get()
      let cleaned = transcript.flatMap(VoicemailTranscripts.redact)
      try transcripts.withCache {
        try $0.complete(job, text: cleaned, now: now)
      }
      return true
    }
  }
#endif
