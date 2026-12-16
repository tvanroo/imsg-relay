import AdditionalSourcesCore
import Foundation
import IMsgRelayCore
import RelayCore

// MARK: - Live Notes Adapter

public enum NotesProjectionHelper {
  public static func normalize(note: AppleNoteRecord) -> NormalizedSourceRecord {
    let timestamp = note.modifiedAt.timeIntervalSince1970 > 0 ? note.modifiedAt : note.createdAt
    let title = ReaderPrivacy.clean(note.title).nilIfEmpty ?? "Untitled Note"
    let folder = ReaderPrivacy.clean(note.folderName ?? "")
    let body = ReaderPrivacy.clean(note.bodyText)
    // A snippet can be a shortened copy of a suppressed body.
    let snippetSource =
      body.isEmpty && !note.bodyText.isEmpty
      ? "" : (ReaderPrivacy.clean(note.snippet).nilIfEmpty ?? body)

    return NormalizedSourceRecord(
      source: .notes,
      rawRecordKey: note.noteID,
      timestamp: timestamp,
      title: title,
      snippet: snippetSource,
      hasPreview: false,
      searchableFields: [title, folder, body],
      payload: .note(text: body, folder: folder)
    )
  }
}

public final class NotesSourceAdapter: NotesSourceReading, @unchecked Sendable {
  private let databasePath: String

  public init(databasePath: String = AdditionalSourcesConfig.defaultNotesDatabasePath) {
    self.databasePath = NSString(string: databasePath).expandingTildeInPath
  }

  public func listNotes() async throws -> [NormalizedSourceRecord] {
    try records(matching: nil).sorted(by: NormalizedSourceRecord.newestFirstOrder)
  }

  public func readNote(matching keyMatch: MCPRecordKeyMatch) async throws -> NormalizedSourceRecord?
  {
    try records(matching: keyMatch).first
  }

  private func records(matching match: MCPRecordKeyMatch?) throws -> [NormalizedSourceRecord] {
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(900))
    let db = try ReadOnlyStore(URL(fileURLWithPath: databasePath))
    guard
      var sql = try AppleNotesSource.eligibleNotesQuery(
        objectColumns: db.columns("ZICCLOUDSYNCINGOBJECT"), dataColumns: db.columns("ZICNOTEDATA"))
    else { throw ReaderError.unsupported }
    var bindings: [ReaderValue] = []
    if case .exact(let key) = match {
      sql += " AND o.ZIDENTIFIER = ?"
      bindings.append(.text(key))
    }
    sql += " ORDER BY o.ZMODIFICATIONDATE1 DESC, o.Z_PK DESC LIMIT 250"
    let rows = try db.rows(sql, bindings)
    var records: [NormalizedSourceRecord] = []
    for row in rows {
      try Task.checkCancellation()
      guard ContinuousClock.now < deadline else { throw ReaderError.busy }
      guard let id = row.string("noteID"), match?.matches(id) != false,
        let note = AppleNotesSource.decodeNote(
          id: id, title: row.string("title"), snippet: row.string("snippet"),
          created: row.double("created"), modified: row.double("modified"),
          folder: row.string("folder"), data: row.data("body"))
      else { continue }
      records.append(NotesProjectionHelper.normalize(note: note))
    }
    try Task.checkCancellation()
    guard ContinuousClock.now < deadline else { throw ReaderError.busy }
    return uniqueRecords(records)
  }
}

// MARK: - Live Voice Memos Adapter

public struct VoiceMemoRecord: Equatable, Sendable, Codable {
  public let recordingID: String
  public let title: String
  public let recordedAt: Date?
  public let durationMs: Int
  public let transcript: String?

  public init(
    recordingID: String,
    title: String,
    recordedAt: Date?,
    durationMs: Int,
    transcript: String? = nil
  ) {
    self.recordingID = recordingID
    self.title = title
    self.recordedAt = recordedAt
    self.durationMs = max(0, durationMs)
    self.transcript = transcript
  }
}

public enum VoiceMemosProjectionHelper {
  public static func normalize(memo: VoiceMemoRecord) -> NormalizedSourceRecord {
    let title = ReaderPrivacy.clean(memo.title).nilIfEmpty ?? "Voice Memo"
    let transcript = ReaderPrivacy.clean(memo.transcript ?? "").nilIfEmpty
    let snippet = transcript ?? "Duration: \(memo.durationMs / 1000)s"
    var searchFields = [title]
    if let transcript { searchFields.append(transcript) }

    return NormalizedSourceRecord(
      source: .voiceMemos,
      rawRecordKey: memo.recordingID,
      timestamp: memo.recordedAt,
      title: title,
      snippet: snippet,
      hasPreview: false,
      searchableFields: searchFields,
      payload: .voiceMemo(durationMs: memo.durationMs, transcript: transcript)
    )
  }
}

public final class VoiceMemosSourceAdapter: VoiceMemosSourceReading, @unchecked Sendable {
  private static let allowedExtensions: Set<String> = ["m4a", "mp4", "aac", "wav", "caf"]
  private let recordingsDirectory: URL

  public init(
    recordingsDirectory: URL = URL(fileURLWithPath: AdditionalSourcesConfig.defaultVoiceMemosPath)
  ) {
    self.recordingsDirectory = recordingsDirectory
  }

  public func listVoiceMemos() async throws -> [NormalizedSourceRecord] {
    try records(matching: nil).sorted(by: NormalizedSourceRecord.newestFirstOrder)
  }

  public func readVoiceMemo(matching keyMatch: MCPRecordKeyMatch) async throws
    -> NormalizedSourceRecord?
  {
    try records(matching: keyMatch).first
  }

  // A file alone is not proof that a recording is active. Never scan the recordings
  // directory or open an audio path, even if the index is missing, busy or unsupported.
  private func records(matching match: MCPRecordKeyMatch?) throws -> [NormalizedSourceRecord] {
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(900))
    guard recordingsDirectory.isFileURL,
      try recordingsDirectory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false
    else { throw ReaderError.denied }
    let db = try ReadOnlyStore(recordingsDirectory.appendingPathComponent("CloudRecordings.db"))
    let columns = try db.columns("ZCLOUDRECORDING")
    var conditions = try Self.eligibility(columns)
    var bindings: [ReaderValue] = []
    if case .exact(let key) = match {
      guard filename(key) == key else { return [] }
      conditions.append("ZPATH IN (?, ?)")
      bindings = [.text(key), .text(recordingsDirectory.appendingPathComponent(key).path)]
    }
    let label = columns.contains("ZCUSTOMLABEL") ? "ZCUSTOMLABEL" : "NULL"
    let transcript =
      ["ZTRANSCRIPT", "ZTRANSCRIPTION", "ZLOCALIZEDTRANSCRIPT"]
      .first(where: columns.contains) ?? "NULL"
    let rows = try db.rows(
      """
      SELECT ZPATH, ZDATE, ZDURATION, \(label) AS label, \(transcript) AS transcript
      FROM ZCLOUDRECORDING WHERE \(conditions.joined(separator: " AND "))
      ORDER BY ZDATE DESC, Z_PK DESC LIMIT 250
      """, bindings)
    var records: [NormalizedSourceRecord] = []
    for row in rows {
      try Task.checkCancellation()
      guard ContinuousClock.now < deadline else { throw ReaderError.busy }
      guard let path = row.string("ZPATH"), let name = filename(path),
        match?.matches(name) != false, let seconds = row.double("ZDATE"),
        (-63_000_000_000.0...252_000_000_000.0).contains(seconds),
        let duration = row.double("ZDURATION"), duration >= 0,
        let durationMs = Int(exactly: (duration * 1000).rounded())
      else { continue }
      let text =
        row.string("transcript")
        ?? row.data("transcript").flatMap { String(data: $0, encoding: .utf8) }
      let memo = VoiceMemoRecord(
        recordingID: name, title: row.string("label") ?? "Voice Memo",
        recordedAt: Date(timeIntervalSinceReferenceDate: seconds),
        durationMs: durationMs, transcript: text)
      records.append(VoiceMemosProjectionHelper.normalize(memo: memo))
    }
    try Task.checkCancellation()
    guard ContinuousClock.now < deadline else { throw ReaderError.busy }
    return uniqueRecords(records)
  }

  private func filename(_ path: String) -> String? {
    guard path.utf8.count <= 4096,
      !path.unicodeScalars.contains(where: {
        CharacterSet.controlCharacters.contains($0)
      })
    else { return nil }
    let name = (path as NSString).lastPathComponent
    guard !name.isEmpty, !name.hasPrefix("."), !name.contains("\\"),
      Self.allowedExtensions.contains((name as NSString).pathExtension.lowercased()),
      path == name || path == recordingsDirectory.appendingPathComponent(name).path
    else { return nil }
    return name
  }

  private static func eligibility(_ columns: Set<String>) throws -> [String] {
    let dates: Set<String> = [
      "ZDELETIONDATE", "ZDELETEDDATE", "ZDELETEDAT", "ZDELETEDATE", "ZDATEDELETED",
      "ZTRASHDATE", "ZTRASHEDDATE",
    ]
    let deleted: Set<String> = [
      "ZDELETED", "ZISDELETED", "ZMARKEDFORDELETION", "ZTRASHED", "ZISTRASHED", "ZISINTRASH",
    ]
    let flags = deleted.union([
      "ZLOCKED", "ZISLOCKED", "ZISPASSWORDPROTECTED", "ZISENCRYPTED", "ZISEXPIRED",
      "ZISSENSITIVE", "ZISHIDDEN", "ZISPRIVATE",
    ])
    guard columns.isSuperset(of: ["Z_PK", "ZPATH", "ZDATE", "ZDURATION"]),
      !columns.isDisjoint(with: dates.union(deleted))
    else { throw ReaderError.unsupported }
    var filters = ["typeof(ZPATH) = 'text'", "length(CAST(ZPATH AS BLOB)) BETWEEN 1 AND 4096"]
    for column in columns.sorted() {
      if dates.contains(column) || column == "ZEXPIRATIONDATE" {
        filters.append("\(column) IS NULL")
      } else if flags.contains(column) {
        filters.append("\(column) = 0")
      } else if ["DELET", "TRASH", "LOCK", "ENCRYPT", "EXPIR", "SENSITIVE", "HIDDEN", "PRIVAT"]
        .contains(where: { column.contains($0) })
      {
        throw ReaderError.unsupported
      }
    }
    return filters
  }
}

// Two eligible rows with the same public identity cannot safely resolve to one detail.
private func uniqueRecords(_ records: [NormalizedSourceRecord]) -> [NormalizedSourceRecord] {
  Dictionary(grouping: records, by: \.rawRecordKey).values.compactMap {
    $0.count == 1 ? $0.first : nil
  }
}

// MARK: - Live Contacts Adapter

public enum ContactsProjectionHelper {
  public static func normalize(record: AppleContactRecord) -> NormalizedSourceRecord {
    let assembled = [record.givenName, record.familyName]
      .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
      .joined(separator: " ")

    let displayName =
      (record.fullName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
        $0.isEmpty ? nil : $0
      } ?? (assembled.isEmpty ? nil : assembled)
      ?? record.phones.first
      ?? record.emails.first
      ?? "Unnamed Contact"

    let snippetParts = [record.phones.first, record.emails.first]
      .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    let snippet = snippetParts.joined(separator: " · ")

    var searchFields = [displayName]
    searchFields.append(contentsOf: record.phones)
    searchFields.append(contentsOf: record.emails)

    return NormalizedSourceRecord(
      source: .contacts,
      rawRecordKey: record.identifier,
      timestamp: nil,
      title: displayName,
      snippet: snippet,
      hasPreview: false,
      searchableFields: searchFields,
      payload: .contact(
        displayName: displayName,
        phones: record.phones,
        emails: record.emails
      )
    )
  }
}

public final class ContactsSourceAdapter: ContactsSourceReading, @unchecked Sendable {
  private let provider: any ContactsSnapshotProviding

  public init(provider: any ContactsSnapshotProviding) {
    self.provider = provider
  }

  public func listContacts() async throws -> [NormalizedSourceRecord] {
    guard provider.authorizationGranted() else {
      throw MCPErrorPayload.tccRequired()
    }
    let (records, _) = try provider.exportCanonicalContacts()
    return records.map(ContactsProjectionHelper.normalize(record:))
      .sorted(by: NormalizedSourceRecord.newestFirstOrder)
  }

  public func readContact(matching keyMatch: MCPRecordKeyMatch) async throws
    -> NormalizedSourceRecord?
  {
    guard provider.authorizationGranted() else {
      throw MCPErrorPayload.tccRequired()
    }
    let (records, _) = try provider.exportCanonicalContacts()
    guard let match = records.first(where: { keyMatch.matches($0.identifier) }) else {
      return nil
    }
    return ContactsProjectionHelper.normalize(record: match)
  }
}

extension String {
  fileprivate var nilIfEmpty: String? {
    isEmpty ? nil : self
  }
}
