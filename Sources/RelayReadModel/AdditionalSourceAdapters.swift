import AdditionalSourcesCore
import Foundation
import IMsgRelayCore
import RelayCore
import SQLite

// MARK: - Live Notes Adapter

public enum NotesProjectionHelper {
  public static func normalize(note: AppleNoteRecord) -> NormalizedSourceRecord {
    let timestamp = note.modifiedAt.timeIntervalSince1970 > 0 ? note.modifiedAt : note.createdAt
    let title =
      note.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? "Untitled Note" : note.title
    let snippetSource =
      note.snippet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? note.bodyText : note.snippet
    let folder = note.folderName ?? ""

    return NormalizedSourceRecord(
      source: .notes,
      rawRecordKey: note.noteID,
      timestamp: timestamp,
      title: title,
      snippet: snippetSource,
      hasPreview: false,
      searchableFields: [title, folder, note.bodyText],
      payload: .note(text: note.bodyText, folder: folder)
    )
  }
}

public final class NotesSourceAdapter: NotesSourceReading, @unchecked Sendable {
  private let databasePath: String

  public init(databasePath: String = AdditionalSourcesConfig.defaultNotesDatabasePath) {
    self.databasePath = NSString(string: databasePath).expandingTildeInPath
  }

  public func listNotes() async throws -> [NormalizedSourceRecord] {
    let notes = try AppleNotesSource.readNotesReadOnly(databasePath: databasePath)
    return notes.map(NotesProjectionHelper.normalize(note:))
      .sorted(by: NormalizedSourceRecord.newestFirstOrder)
  }

  public func readNote(matching keyMatch: MCPRecordKeyMatch) async throws -> NormalizedSourceRecord?
  {
    let notes = try AppleNotesSource.readNotesReadOnly(databasePath: databasePath)
    guard let match = notes.first(where: { keyMatch.matches($0.noteID) }) else {
      return nil
    }
    return NotesProjectionHelper.normalize(note: match)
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
    let title =
      memo.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? "Voice Memo" : memo.title
    let snippet =
      memo.transcript?.trimmingCharacters(in: .whitespacesAndNewlines)
      .nilIfEmpty ?? "Duration: \(memo.durationMs / 1000)s"

    var searchFields = [title]
    if let transcript = memo.transcript {
      searchFields.append(transcript)
    }

    return NormalizedSourceRecord(
      source: .voiceMemos,
      rawRecordKey: memo.recordingID,
      timestamp: memo.recordedAt,
      title: title,
      snippet: snippet,
      hasPreview: false,
      searchableFields: searchFields,
      payload: .voiceMemo(durationMs: memo.durationMs, transcript: memo.transcript)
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
    let records = try readMetadataOnly()
    return records.map(VoiceMemosProjectionHelper.normalize(memo:))
      .sorted(by: NormalizedSourceRecord.newestFirstOrder)
  }

  public func readVoiceMemo(matching keyMatch: MCPRecordKeyMatch) async throws
    -> NormalizedSourceRecord?
  {
    let records = try readMetadataOnly()
    guard let match = records.first(where: { keyMatch.matches($0.recordingID) }) else {
      return nil
    }
    return VoiceMemosProjectionHelper.normalize(memo: match)
  }

  /// Reads ONLY directory metadata and CloudRecordings.db SQLite metadata.
  /// Never reads audio bytes or runs transcription.
  private func readMetadataOnly() throws -> [VoiceMemoRecord] {
    let fm = FileManager.default
    guard fm.fileExists(atPath: recordingsDirectory.path) else {
      throw MCPErrorPayload.tccRequired()
    }

    let dbMeta = loadSQLiteMetadata()
    let dirEntries =
      (try? fm.contentsOfDirectory(
        at: recordingsDirectory,
        includingPropertiesForKeys: [
          .isRegularFileKey, .creationDateKey, .contentModificationDateKey,
        ],
        options: [.skipsHiddenFiles]
      )) ?? []

    var byID: [String: VoiceMemoRecord] = [:]

    for url in dirEntries where Self.allowedExtensions.contains(url.pathExtension.lowercased()) {
      let filename = url.lastPathComponent
      let attrs = try? fm.attributesOfItem(atPath: url.path)
      let fileDate = (attrs?[.modificationDate] as? Date) ?? (attrs?[.creationDate] as? Date)
      let meta = dbMeta[filename]
      let title = meta?.title ?? url.deletingPathExtension().lastPathComponent
      let recordedAt = meta?.recordedAt ?? fileDate
      let durationMs = max(0, Int(((meta?.durationSeconds ?? 0) * 1000.0).rounded()))
      byID[filename] = VoiceMemoRecord(
        recordingID: filename,
        title: title,
        recordedAt: recordedAt,
        durationMs: durationMs,
        transcript: meta?.transcript
      )
    }

    for (filename, meta) in dbMeta where byID[filename] == nil {
      let title =
        meta.title ?? URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
      let durationMs = max(0, Int(((meta.durationSeconds ?? 0) * 1000.0).rounded()))
      byID[filename] = VoiceMemoRecord(
        recordingID: filename,
        title: title,
        recordedAt: meta.recordedAt,
        durationMs: durationMs,
        transcript: meta.transcript
      )
    }

    return Array(byID.values)
  }

  private struct SQLiteMemoMeta {
    let title: String?
    let recordedAt: Date?
    let durationSeconds: Double?
    let transcript: String?
  }

  private func loadSQLiteMetadata() -> [String: SQLiteMemoMeta] {
    let dbURL = recordingsDirectory.appendingPathComponent("CloudRecordings.db")
    guard FileManager.default.fileExists(atPath: dbURL.path),
      let db = try? Connection(dbURL.path, readonly: true)
    else {
      return [:]
    }
    try? db.execute("PRAGMA query_only = ON;")

    var columns: Set<String> = []
    if let tableInfo = try? db.prepare("PRAGMA table_info(ZCLOUDRECORDING)") {
      for row in tableInfo {
        if let col = row[1] as? String {
          columns.insert(col.uppercased())
        }
      }
    }
    guard columns.contains("ZPATH") else { return [:] }

    let labelCol = columns.contains("ZCUSTOMLABEL") ? "ZCUSTOMLABEL" : "NULL"
    let dateCol = columns.contains("ZDATE") ? "ZDATE" : "NULL"
    let durCol = columns.contains("ZDURATION") ? "ZDURATION" : "NULL"
    let transcriptCol: String
    if columns.contains("ZTRANSCRIPT") {
      transcriptCol = "ZTRANSCRIPT"
    } else if columns.contains("ZTRANSCRIPTION") {
      transcriptCol = "ZTRANSCRIPTION"
    } else if columns.contains("ZLOCALIZEDTRANSCRIPT") {
      transcriptCol = "ZLOCALIZEDTRANSCRIPT"
    } else {
      transcriptCol = "NULL"
    }

    let sql = """
      SELECT ZPATH, \(labelCol), \(dateCol), \(durCol), \(transcriptCol)
      FROM ZCLOUDRECORDING
      WHERE ZPATH IS NOT NULL
      """
    guard let stmt = try? db.prepare(sql) else { return [:] }

    var result: [String: SQLiteMemoMeta] = [:]
    for row in stmt {
      guard let zpath = row[0] as? String, !zpath.isEmpty else { continue }
      let filename = URL(fileURLWithPath: zpath).lastPathComponent
      let label = (row[1] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
      let recordedAt = (row[2] as? Double).map { Date(timeIntervalSinceReferenceDate: $0) }
      let duration = row[3] as? Double
      let transcript: String?
      if let text = row[4] as? String {
        transcript = text.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
      } else if let blob = row[4] as? SQLite.Blob,
        let utf8 = String(data: Data(blob.bytes), encoding: .utf8)
      {
        transcript = utf8.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
      } else {
        transcript = nil
      }

      result[filename] = SQLiteMemoMeta(
        title: label,
        recordedAt: recordedAt,
        durationSeconds: duration,
        transcript: transcript
      )
    }
    return result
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
