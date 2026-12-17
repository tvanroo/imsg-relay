import AdditionalSourcesCore
import Foundation
import IMsgRelayCore
import RelayCore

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
  private static let path = try? NSRegularExpression(
    pattern: #"(?i)(?:\bfile:|(?:^|[\s=("'<>])(?:~?/|\.\.?/)\S|\\|%(?:25)*(?:2f|5c))"#)

  private static func safeText(_ raw: String?, limit: Int) -> String? {
    guard let raw, !raw.isEmpty, raw.utf8.count <= limit,
      !raw.hasPrefix("bplist"), !raw.hasPrefix("<?xml"), !raw.hasPrefix("<plist"),
      !raw.unicodeScalars.contains(where: {
        $0.properties.generalCategory == .control && $0 != "\t" && $0 != "\r" && $0 != "\n"
      }), let path
    else { return nil }
    let text = ReaderPrivacy.clean(raw)
    guard !text.isEmpty, text.utf8.count <= limit,
      path.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) == nil
    else { return nil }
    return text
  }

  public static func normalize(memo: VoiceMemoRecord) -> NormalizedSourceRecord {
    let title = safeText(memo.title, limit: 4096) ?? "Voice Memo"
    let transcript = safeText(memo.transcript, limit: 48 * 1024)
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

public final class VoiceMemosSourceAdapter: VoiceMemosSourceReading, Sendable {
  private static let allowedExtensions: Set<String> = ["m4a", "mp4", "aac", "wav", "caf"]
  private let recordingsDirectory: URL

  public init(
    recordingsDirectory: URL = URL(fileURLWithPath: AdditionalSourcesConfig.defaultVoiceMemosPath)
  ) {
    self.recordingsDirectory = recordingsDirectory
  }

  public func listVoiceMemos() async throws -> [NormalizedSourceRecord] {
    try records(names: nil).sorted(by: NormalizedSourceRecord.newestFirstOrder)
  }

  public func readVoiceMemo(matching keyMatch: MCPRecordKeyMatch) async throws
    -> NormalizedSourceRecord?
  {
    let names: [String]?
    switch keyMatch {
    case .exact(let name):
      guard filename(name) == name else { return nil }
      names = [name]
    case .sha256Digest:
      names = nil
    }
    let matches = try records(names: names).filter { keyMatch.matches($0.rawRecordKey) }
    return matches.count == 1 ? matches.first : nil
  }

  func verify(_ records: [NormalizedSourceRecord]) async throws {
    guard !records.isEmpty else { return }
    let names = Set(records.map(\.rawRecordKey))
    guard names.count <= 250, names.allSatisfy({ filename($0) == $0 }) else {
      throw MCPErrorPayload.itemUnavailable()
    }
    let current: [NormalizedSourceRecord]
    do {
      current = try self.records(names: names.sorted())
    } catch ReaderError.unavailable {
      throw MCPErrorPayload.itemUnavailable()
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      throw MCPErrorPayload.itemUnavailable()
    }
    guard current.count == names.count, records.allSatisfy(current.contains) else {
      throw MCPErrorPayload.itemUnavailable()
    }
  }

  private func check(_ deadline: ContinuousClock.Instant) throws {
    try Task.checkCancellation()
    guard ContinuousClock.now < deadline else { throw ReaderError.busy }
  }

  // Never scan the recordings directory or open audio. Narrow the index to candidate
  // keys first, then decode text only for unambiguous, currently eligible recordings.
  private func records(names: [String]?, limit: Int = 250) throws -> [NormalizedSourceRecord] {
    let deadline = MCPReadBudget.cutoff
    try check(deadline)
    guard recordingsDirectory.isFileURL,
      try recordingsDirectory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false
    else { throw ReaderError.denied }
    let url = recordingsDirectory.appendingPathComponent("CloudRecordings.db")
    let before = try ReaderPrivacy.snapshot([url])
    let info = try ReaderPrivacy.regularFile(url)
    let db = try ReadOnlyStore(url, deadline: deadline)
    let columns = try db.columns("ZCLOUDRECORDING")
    let ids = try candidateKeys(
      db, columns: columns, names: names, limit: limit, deadline: deadline)
    guard !ids.isEmpty else { return [] }
    let rows = try readMetadata(db, columns: columns, ids: ids)
    var records: [NormalizedSourceRecord] = []
    for row in rows {
      try check(deadline)
      guard let id = row.int("Z_PK"), let path = row.string("ZPATH"), let name = filename(path),
        let seconds = row.double("ZDATE"),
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
      var record = VoiceMemosProjectionHelper.normalize(memo: memo)
      record.voiceMemoVersion = ReaderPrivacy.key(
        String(info.st_dev), String(info.st_ino), String(id), path,
        row.string("identity") ?? "", String(row.int("revision") ?? -1))
      records.append(record)
    }
    try check(deadline)
    guard try ReaderPrivacy.snapshot([url]) == before else { throw ReaderError.busy }
    return uniqueRecords(records)
  }

  private static func placeholders(_ count: Int) -> String {
    Array(repeating: "?", count: count).joined(separator: ",")
  }

  private func paths(_ names: [String]) -> [ReaderValue] {
    names.flatMap { name -> [ReaderValue] in
      [.text(name), .text(recordingsDirectory.appendingPathComponent(name).path)]
    }
  }

  private func candidateKeys(
    _ db: ReadOnlyStore, columns: Set<String>, names: [String]?, limit: Int,
    deadline: ContinuousClock.Instant
  ) throws -> [Int64] {
    var conditions = try Self.eligibility(columns)
    let key = try db.rows(
      "SELECT name,type FROM pragma_table_info('ZCLOUDRECORDING') WHERE pk>0 LIMIT 2")
    guard key.count == 1, key.first?.string("name")?.uppercased() == "Z_PK",
      key.first?.string("type")?.uppercased() == "INTEGER"
    else { throw ReaderError.unsupported }
    let bindings = names.map(paths) ?? []
    if !bindings.isEmpty {
      conditions.append("ZPATH COLLATE BINARY IN (\(Self.placeholders(bindings.count)))")
    }
    let rows = try db.rows(
      """
      SELECT Z_PK, ZPATH FROM ZCLOUDRECORDING WHERE \(conditions.joined(separator: " AND "))
      ORDER BY ZDATE DESC, Z_PK DESC LIMIT ?
      """, bindings + [.int(Int64(limit))], limit: limit)
    var candidates: [(id: Int64, name: String)] = []
    for row in rows {
      try check(deadline)
      guard let id = row.int("Z_PK"), let path = row.string("ZPATH"), let name = filename(path)
      else { continue }
      candidates.append((id, name))
    }

    // An older occurrence beyond the page, an absolute path, or even a protected
    // row can make a filename ambiguous. Do not read its label or transcript.
    var result: [Int64] = []
    for offset in stride(from: 0, to: candidates.count, by: 100) {
      try check(deadline)
      let batch = candidates[offset...].prefix(100)
      let paths = paths(batch.map(\.name))
      let occurrences = try db.rows(
        """
        SELECT ZPATH, COUNT(*) AS occurrences FROM ZCLOUDRECORDING
        WHERE ZPATH COLLATE NOCASE IN (\(Self.placeholders(paths.count)))
        GROUP BY ZPATH COLLATE NOCASE LIMIT 201
        """, paths)
      var counts: [String: Int64] = [:]
      for row in occurrences {
        guard let path = row.string("ZPATH"), let count = row.int("occurrences")
        else { throw ReaderError.unsupported }
        counts[(path as NSString).lastPathComponent.lowercased(), default: 0] += count
      }
      for item in batch where counts[item.name.lowercased()] == 1 {
        result.append(item.id)
      }
    }
    return result
  }

  private func readMetadata(_ db: ReadOnlyStore, columns: Set<String>, ids: [Int64]) throws
    -> [ReaderRow]
  {
    let label = columns.contains("ZCUSTOMLABEL") ? "ZCUSTOMLABEL" : "NULL"
    let transcript =
      ["ZTRANSCRIPT", "ZTRANSCRIPTION", "ZLOCALIZEDTRANSCRIPT"]
      .first(where: columns.contains) ?? "NULL"
    let identity = ["ZUNIQUEID", "ZUUID", "ZIDENTIFIER"].first(where: columns.contains) ?? "NULL"
    let revision = columns.contains("Z_OPT") ? "Z_OPT" : "NULL"
    return try db.rows(
      """
      SELECT Z_PK, ZPATH, ZDATE, ZDURATION, \(revision) AS revision,
        CASE WHEN length(CAST(\(identity) AS BLOB)) <= 512 THEN hex(\(identity)) END AS identity,
        CASE WHEN length(CAST(\(label) AS BLOB)) <= 4096 THEN \(label) END AS label,
        CASE WHEN length(CAST(\(transcript) AS BLOB)) <= 49152 THEN \(transcript) END AS transcript
      FROM ZCLOUDRECORDING WHERE Z_PK IN (\(Self.placeholders(ids.count))) LIMIT 250
      """, ids.map(ReaderValue.int))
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
    var filters = [
      "Z_PK > 0", "typeof(ZPATH) = 'text'", "length(CAST(ZPATH AS BLOB)) BETWEEN 1 AND 4096",
    ]
    for column in columns.sorted() {
      if dates.contains(column) || column == "ZEXPIRATIONDATE" {
        filters.append("\(column) IS NULL")
      } else if flags.contains(column) {
        filters.append("typeof(\(column)) = 'integer' AND \(column) = 0")
      } else if [
        "DELET", "TRASH", "LOCK", "ENCRYPT", "EXPIR", "SENSITIVE", "HIDDEN", "PRIVAT", "PROTECT",
        "RESTRICT", "REVOK", "REMOV", "PASSWORD",
      ]
      .contains(where: { column.contains($0) }) {
        throw ReaderError.unsupported
      }
    }
    return filters
  }
}

extension VoiceMemosSourceAdapter {
  package enum ReadinessSample: Sendable {
    case empty, metadataOnly, audioOnly, transcriptOnly, separate, both
  }

  /// Only report availability. Use the same eligibility checks and sanitized projection as MCP.
  /// A local file is a setup hint, never a prerequisite for reading metadata or transcripts.
  package func readinessSample() throws -> ReadinessSample {
    let deadline = MCPReadBudget.cutoff
    let sample = try records(names: nil, limit: 16)
    guard !sample.isEmpty else { return .empty }
    var foundAudio = false
    var foundText = false
    for record in sample {
      try check(deadline)
      guard case .voiceMemo(_, let transcript) = record.payload else { continue }
      let file = recordingsDirectory.appendingPathComponent(record.rawRecordKey, isDirectory: false)
      let audio =
        ((try? ReaderPrivacy.regularFile(file).st_size) ?? 0) > 0
        && FileManager.default.isReadableFile(atPath: file.path)
      try check(deadline)
      if audio && transcript != nil { return .both }
      foundAudio = foundAudio || audio
      foundText = foundText || transcript != nil
    }
    switch (foundAudio, foundText) {
    case (true, true): return .separate
    case (true, false): return .audioOnly
    case (false, true): return .transcriptOnly
    case (false, false): return .metadataOnly
    }
  }
}
