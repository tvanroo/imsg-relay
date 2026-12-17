#if os(macOS)
  import CryptoKit
  import Darwin
  import Foundation
  import IMsgRelayCore
  import RelayCore

  public struct VoicemailCopyConsent: Codable, Equatable, Sendable {
    public let revision: UUID
    public let since: Date
    public let reviewAudio: Bool
    // Legacy ledgers use the initial consent revision. A change in audio preference
    // invalidates previews and recording decisions, but keeps approved history.
    private var historyAuthorization: UUID?
    fileprivate var historyRevision: UUID { historyAuthorization ?? revision }

    public func reviewingAudio(_ enabled: Bool) -> Self {
      guard reviewAudio != enabled else { return self }
      var updated = Self(since: since, reviewAudio: enabled, needsSetup: needsSetup == true)
      updated.historyAuthorization = historyRevision
      return updated
    }

    // Old consents already have a ledger. Never recreate it if it disappears.
    public private(set) var needsSetup: Bool?
    public func ready() -> Self {
      var saved = self
      saved.needsSetup = nil
      return saved
    }
    public init(since: Date = Date(), reviewAudio: Bool, needsSetup: Bool = false) {
      self.needsSetup = needsSetup ? true : nil
      self.revision = UUID()
      self.since = since
      self.reviewAudio = reviewAudio
    }
  }

  public struct VoicemailHistoryPreview: Sendable {
    fileprivate let revision: UUID
    fileprivate let mailbox: String
    fileprivate var keys = Set<String>()
    fileprivate var next: Int64?
    public var hasMore: Bool { next != nil }
    public fileprivate(set) var estimatedBytes: Int64 = 0
    public var count: Int { keys.count }
  }

  public struct VoicemailCopyProgress: Sendable {
    public fileprivate(set) var hasMore = false
    /// A continued scan can finish without covering the whole mailbox in this pass.
    public fileprivate(set) var isPartial = false
    public fileprivate(set) var confirmed = 0
    public fileprivate(set) var pending = 0
    public fileprivate(set) var withheld = 0
    public fileprivate(set) var uncertainReference: String?
    public fileprivate(set) var needsReview: VoicemailAudioReview?
  }

  public struct VoicemailAudioReview: Sendable, Equatable {
    fileprivate let id: String
    fileprivate let revision: UUID
    fileprivate let reference: String
    fileprivate let fingerprint: String
    public let date: Date
  }

  public actor VoicemailGmailArchive {
    public typealias Recheck = @Sendable () async -> Bool
    public typealias Authorize = @Sendable () async throws -> Void
    public typealias Transport = @Sendable (@escaping Authorize) -> any GmailAPIClient
    typealias Lookup =
      @Sendable (LocalVoicemail) -> (whisper: String?, pending: Bool, withholdAudio: Bool)

    // An interrupted insert is indeterminate until the owner checks Gmail. Never replay it.
    private enum Receipt: String, Codable {
      case uncertain, confirmed, withheld, resolved
    }
    private struct Scan: Codable, Equatable {
      let authorization: UUID
      // Newer rows are checked before seeking into the older part of the same scan.
      let head: Int64
      let next: Int64
    }

    private struct Ledger: Codable, Equatable {
      var scan: Scan?
      var receipts = [String: Receipt]()
      var history = [String: UUID]()
    }
    public enum Failure: Error {
      case expired, invalidLedger, excessiveHistory, unavailable
    }

    private let source: VoicemailSource
    private let lookup: Lookup
    private let key: SymmetricKey
    private let mailbox: String
    private let file: URL
    private var ledger: Ledger
    private var active = false
    private var decisions = [String: (revision: UUID, fingerprint: String, allow: Bool)]()
    // Pruning needs a complete pass. After a restart, defer it to the next full pass.
    private var unseen: Set<String>?
    private var currentReview: VoicemailAudioReview?
    private let limit = 400  // 25 records per read, with an explicit upper bound on history.

    static func canCreateKey(in directory: URL) throws -> Bool {
      do {
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        return !files.contains { $0.hasSuffix(".bin") }
      } catch CocoaError.fileReadNoSuchFile {
        return true
      }
    }

    public static func open(email: String, creating: Bool) throws -> VoicemailGmailArchive {
      let directory = RelayCorePaths.appSupportDirectory.appendingPathComponent(
        "Voicemail Gmail", isDirectory: true)
      let allowCreation = try creating && canCreateKey(in: directory)
      let key = try VoicemailKey.deviceKey(purpose: "gmail-receipts", allowCreation: allowCreation)
      return try VoicemailGmailArchive(
        email: email, source: .live, key: key, directory: directory,
        creating: creating, lookup: { VoicemailTranscripts.shared.archiveLookup(for: $0) })
    }

    init(
      email: String, source: VoicemailSource, key: SymmetricKey, directory: URL,
      creating: Bool, lookup: @escaping Lookup
    ) throws {
      let account = GoogleDestinationsStore.mailboxKey(email)
      guard !account.isEmpty else { throw Failure.unavailable }
      self.mailbox = SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }
        .joined()
      self.source = source
      self.lookup = lookup
      self.key = key
      self.file = directory.appendingPathComponent(mailbox + ".bin")
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let fd = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
      guard fd >= 0 else { throw Failure.invalidLedger }
      defer { close(fd) }
      guard fchmod(fd, 0o700) == 0 else { throw Failure.invalidLedger }
      let lock = try Self.acquire(file)
      defer { close(lock) }
      var location = directory
      var flags = URLResourceValues()
      flags.isExcludedFromBackup = true
      try location.setResourceValues(flags)
      do {
        self.ledger = try Self.read(file, key: key, mailbox: mailbox)
      } catch CocoaError.fileReadNoSuchFile where creating {
        self.ledger = Ledger()
        try Self.write(ledger, to: file, key: key, mailbox: mailbox)
      }
    }

    private static func transcript(_ raw: String) -> String? {
      guard raw.utf8.count <= 262_144 else { return nil }
      let clean = ReaderPrivacy.clean(raw)
      return clean.rangeOfCharacter(from: .alphanumerics) == nil ? nil : clean
    }

    private func reference(_ item: LocalVoicemail) -> String {
      HMAC<SHA256>.authenticationCode(for: Data((mailbox + "/" + item.id).utf8), using: key)
        .map { String(format: "%02x", $0) }.joined()
    }

  }

  // MARK: - History and recording review

  extension VoicemailGmailArchive {
    public func preview(consent: VoicemailCopyConsent, allowed: Recheck) async throws
      -> VoicemailHistoryPreview
    {
      try await preview(consent: consent, after: nil, allowed: allowed)
    }

    public func preview(
      consent: VoicemailCopyConsent, after previous: VoicemailHistoryPreview?, allowed: Recheck
    ) async throws -> VoicemailHistoryPreview {
      if let previous {
        guard previous.revision == consent.revision, previous.mailbox == mailbox, previous.hasMore
        else { throw Failure.expired }
      }
      var preview = VoicemailHistoryPreview(revision: consent.revision, mailbox: mailbox)
      var cursor = previous?.next
      for _ in 0..<limit {
        try Task.checkCancellation()
        guard await allowed() else { throw Failure.expired }
        let page = try source.page(cursor: cursor)
        for item in page.items where item.date < consent.since {
          let ref = reference(item)
          guard ledger.receipts[ref] == nil, ledger.history[ref] != consent.historyRevision,
            preview.keys.insert(ref).inserted
          else { continue }
          let text = item.appleText?.utf8.count ?? 0
          let size =
            consent.reviewAudio
            ? (try? item.audioURL?.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 : 0
          preview.estimatedBytes += Int64(
            2048 + min(262144, text + 2048) * 3 + min(10_000_000, size) * 14 / 10)
        }
        guard let next = page.next else { return preview }
        cursor = next
      }
      guard await allowed(), !Task.isCancelled else { throw Failure.expired }
      if let cursor, try source.hasRows(before: cursor) { preview.next = cursor }
      return preview
    }

    public func approve(_ preview: VoicemailHistoryPreview, consent: VoicemailCopyConsent) throws {
      guard preview.mailbox == mailbox, preview.revision == consent.revision else {
        throw Failure.expired
      }
      try update { state in
        for ref in preview.keys where state.receipts[ref] == nil {
          state.history[ref] = consent.historyRevision
        }
      }
    }

    public func cancelHistory() throws {
      decisions.removeAll()
      currentReview = nil
      unseen = nil
      if !ledger.history.isEmpty || ledger.scan != nil {
        try update { state in
          state.history.removeAll()
          state.scan = nil
        }
      }
    }

    public func markReviewed(reference: String, confirmedMissing: Bool) throws {
      guard !active, ledger.receipts[reference] == .uncertain else { throw Failure.expired }
      try update {
        $0.receipts[reference] = confirmedMissing ? nil : .resolved
        if !confirmedMissing { $0.history[reference] = nil }
      }
    }

    public func playback(_ review: VoicemailAudioReview) async throws -> Data {
      guard let item = try source.entry(id: review.id), reference(item) == review.reference,
        item.fingerprint == review.fingerprint
      else { throw Failure.expired }
      let bytes = try await item.verifiedAudio()
      guard try source.entry(id: review.id)?.fingerprint == review.fingerprint else {
        throw Failure.expired
      }
      return bytes
    }

    public func decide(_ review: VoicemailAudioReview, approvedDigest: Data?) {
      decisions[review.reference] = (
        review.revision, approvedDigest?.base64EncodedString() ?? "", approvedDigest != nil
      )
    }

  }

  // MARK: - Background delivery

  extension VoicemailGmailArchive {
    public func reconcile(
      consent: VoicemailCopyConsent, clientID: String,
      labelName: String = RelayConfig.defaultVoicemailLabel, transport: Transport,
      allowed: @escaping Recheck
    ) async throws -> VoicemailCopyProgress {
      guard !active, RelayConfig.voicemailLabelIssue(labelName) == nil else {
        throw Failure.unavailable
      }
      active = true
      defer { active = false }
      var progress = VoicemailCopyProgress()
      // Early returns after an uncertain delivery never have a complete pending count.
      progress.isPartial = true
      var seen = Set<String>()
      var cursor: Int64?
      var delivered = 0
      var resume = ledger.scan?.authorization == consent.historyRevision ? ledger.scan : nil
      var head: Int64?
      if resume == nil { unseen = Set(ledger.history.keys).union(decisions.keys) }
      for _ in 0..<limit {
        try Task.checkCancellation()
        guard await allowed() else { throw Failure.expired }
        let page = try source.page(cursor: cursor)
        // Keep the displayed recording available across windows without holding the
        // scan in place. Re-read the source and apply the same eligibility checks.
        var items = page.items
        if cursor == nil, let review = currentReview, review.revision == consent.revision,
          let item = try source.entry(id: review.id), reference(item) == review.reference
        {
          items.insert(item, at: 0)
        }
        for item in items {
          let ref = reference(item)
          guard seen.insert(ref).inserted, ledger.receipts[ref] == nil,
            item.date >= consent.since || ledger.history[ref] == consent.historyRevision
          else { continue }
          if delivered >= 10 {
            progress.pending += 1
            continue
          }
          let cached = lookup(item)
          let whisper = cached.whisper.flatMap(Self.transcript)
          let apple = item.appleText.flatMap(Self.transcript)
          guard !cached.pending, apple != nil || whisper != nil else {
            progress.pending += 1
            continue
          }
          let sensitive =
            cached.withholdAudio || (item.appleText != nil && apple == nil)
            || (cached.whisper != nil && whisper == nil)
          var audio: Data?
          if consent.reviewAudio, !sensitive, let stamp = item.fingerprint {
            let review = VoicemailAudioReview(
              id: item.id, revision: consent.revision, reference: ref,
              fingerprint: stamp, date: item.date)
            guard let decision = decisions[ref], decision.revision == consent.revision else {
              progress.needsReview = progress.needsReview ?? review
              progress.pending += 1
              continue
            }
            if decision.allow {
              let bytes = try await playback(review)
              guard Data(SHA256.hash(data: bytes)).base64EncodedString() == decision.fingerprint
              else {
                decisions[ref] = nil
                throw Failure.expired
              }
              audio = bytes
            }
          }
          let mime = try EmailBuilder.voicemail(
            reference: ref, date: item.date, duration: item.duration, maskedCaller: item.caller,
            whisper: whisper, apple: apple, audio: audio,
            fileExtension: item.audioURL?.pathExtension.lowercased())
          let stamp = item.fingerprint
          let client = transport {
            try await self.reserve(
              item, stamp: stamp, reference: ref, cached: cached,
              consent: consent, allowed: allowed)
          }
          guard await allowed() else { throw Failure.expired }
          let labels = try await client.ensureLabels(names: [labelName], clientID: clientID)
          guard let label = labels[labelName], !label.isEmpty else { throw Failure.unavailable }
          do {
            let result = try await client.importMessage(
              rawMime: mime, labelIDs: [label], threadID: nil, clientID: clientID)
            guard !result.messageID.isEmpty, ledger.receipts[ref] == .uncertain else {
              throw Failure.unavailable
            }
            try update {
              $0.receipts[ref] = consent.reviewAudio && audio == nil ? .withheld : .confirmed
              $0.history[ref] = nil
            }
            decisions[ref] = nil
            delivered += 1
          } catch {
            // Before the literal/POST has been released, retry on a later reconciliation.
            // After release the durable .uncertain record prevents blind replays.
            if ledger.receipts[ref] != .uncertain { throw error }
            return summary(progress)
          }
        }
        cursor = page.next
        guard let next = cursor else { break }
        if head == nil { head = next }
        // More than one page may have arrived since an earlier recording was queued.
        if let saved = resume, next <= saved.head {
          cursor = min(next, saved.next)
          resume = nil
        }
      }
      guard await allowed(), !Task.isCancelled else { throw Failure.expired }
      if let next = cursor, try !source.hasRows(before: next) { cursor = nil }
      progress.hasMore = cursor != nil
      progress.isPartial = progress.hasMore || ledger.scan?.authorization == consent.historyRevision
      currentReview = progress.needsReview
      // Finish a full delivery batch before moving on to older records.
      if delivered < 10 {
        let next = cursor.map {
          Scan(authorization: consent.historyRevision, head: head ?? $0, next: $0)
        }
        try checkpoint(next, seen: seen, consent: consent)
      }
      return summary(progress)
    }

    private func checkpoint(_ next: Scan?, seen: Set<String>, consent: VoicemailCopyConsent)
      throws
    {
      unseen?.subtract(seen)
      let missing = next == nil ? unseen ?? [] : []
      if ledger.scan != next || !missing.isEmpty
        || ledger.history.values.contains(where: { $0 != consent.historyRevision })
      {
        try update { state in
          state.scan = next
          state.history = state.history.filter {
            !missing.contains($0.key) && $0.value == consent.historyRevision
          }
        }
      }
      decisions = decisions.filter {
        !missing.contains($0.key) && $0.value.revision == consent.revision
      }
      if next == nil { unseen = nil }
    }

    private func reserve(
      _ item: LocalVoicemail, stamp: String?, reference: String,
      cached: (whisper: String?, pending: Bool, withholdAudio: Bool), consent: VoicemailCopyConsent,
      allowed: Recheck
    ) async throws {
      guard await allowed(), !Task.isCancelled, ledger.receipts[reference] == nil,
        item.date >= consent.since || ledger.history[reference] == consent.historyRevision,
        let current = try source.entry(id: item.id), current.date == item.date,
        current.duration == item.duration, current.caller == item.caller,
        current.fingerprint == stamp, current.appleText == item.appleText, lookup(current) == cached
      else { throw Failure.expired }
      try update { $0.receipts[reference] = .uncertain }
    }

    private func summary(_ result: VoicemailCopyProgress) -> VoicemailCopyProgress {
      var progress = result
      for (reference, status) in ledger.receipts {
        switch status {
        case .confirmed: progress.confirmed += 1
        case .withheld:
          progress.confirmed += 1
          progress.withheld += 1
        case .uncertain: progress.uncertainReference = reference
        case .resolved: break
        }
      }
      return progress
    }
  }

  // MARK: - Receipt ledger

  extension VoicemailGmailArchive {
    // Keep the lock separate from the atomically replaced receipt document. A stale
    // second process must not release a second copy after another process reserved it.
    private static func acquire(_ file: URL) throws -> Int32 {
      let path = file.appendingPathExtension("lock").path
      let fd = Darwin.open(
        path, O_RDWR | O_CREAT | O_NOFOLLOW_ANY | O_CLOEXEC | O_EXLOCK | O_NONBLOCK, 0o600)
      guard fd >= 0 else { throw Failure.invalidLedger }
      return fd
    }

    private static func read(_ file: URL, key: SymmetricKey, mailbox: String) throws -> Ledger {
      let fd = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
      if fd < 0 && errno == ENOENT { throw CocoaError(.fileReadNoSuchFile) }
      guard fd >= 0 else { throw Failure.invalidLedger }
      let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      defer { try? handle.close() }
      var info = stat()
      guard fstat(fd, &info) == 0, info.st_nlink == 1, info.st_uid == getuid(),
        info.st_mode & S_IFMT == S_IFREG, info.st_size < 32 * 1024 * 1024,
        let data = try handle.readToEnd()
      else { throw Failure.invalidLedger }
      let box = try AES.GCM.SealedBox(combined: data)
      let bytes = try AES.GCM.open(box, using: key, authenticating: Data(mailbox.utf8))
      return try JSONDecoder().decode(Ledger.self, from: bytes)
    }

    private static func write(_ ledger: Ledger, to file: URL, key: SymmetricKey, mailbox: String)
      throws
    {
      let bytes = try JSONEncoder().encode(ledger)
      let box = try AES.GCM.seal(bytes, using: key, authenticating: Data(mailbox.utf8))
      guard let data = box.combined else { throw Failure.invalidLedger }
      guard data.count < 32 * 1024 * 1024 else { throw Failure.excessiveHistory }
      try data.write(to: file, options: .atomic)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    private func update(_ change: (inout Ledger) -> Void) throws {
      let lock = try Self.acquire(file)
      defer { close(lock) }
      let current = try Self.read(file, key: key, mailbox: mailbox)
      guard current == ledger else {
        ledger = current
        throw Failure.expired
      }
      var next = ledger
      change(&next)
      try Self.write(next, to: file, key: key, mailbox: mailbox)
      ledger = next
    }
  }
#endif
