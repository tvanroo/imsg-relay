import Foundation

/// Local snapshot of played and saved episodes. No network lookups or media playback.
/// The saved flag and auto-suggested episodes are not evidence of Playing Next membership.
struct PodcastsReader: SQLiteAccessProbing {
  private static let windowSize = 250
  private let library: URL
  private let cache: URL

  init(
    group: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
      "Library/Group Containers/243LU875E5.groups.com.apple.podcasts"
    )
  ) {
    library = group.appendingPathComponent("Documents/MTLibrary.sqlite")
    cache = group.appendingPathComponent("Library/Cache/Assets/TTML", isDirectory: true)
  }

  func probeAccess(for selection: MCPResourceSelection?) async throws -> TCCAuthorizationStatus {
    if let selection {
      guard !selection.resourceIDs.isEmpty, !selection.exceedsLimit(for: .podcasts),
        selection.fields.isSubset(of: LiveScopedReaders.fields(for: .podcasts))
      else { return .restricted }
    }
    let status = ReaderPrivacy.status([library])
    guard status == .authorized else { return status }
    let deadline = min(MCPReadBudget.cutoff, .now.advanced(by: .milliseconds(200)))
    let snapshot = try ReaderPrivacy.snapshot([library])
    let db = try ReadOnlyStore(library, deadline: deadline)
    let schema = try Schema(db)
    if let selection {
      // Discovery must not read episodes or open the optional transcript cache.
      try schema.requireActivity(db, fields: selection.fields)
      let shows = try schema.shows(db, selected: selection.resourceIDs, deadline: deadline)
      guard !shows.isEmpty else { return .restricted }
    }
    guard try ReaderPrivacy.snapshot([library]) == snapshot else { throw ReaderError.busy }
    return .authorized
  }

  func resources() async throws -> [MCPReaderResource] {
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(900))
    let snapshot = try ReaderPrivacy.snapshot([library])
    let db = try ReadOnlyStore(library, deadline: deadline)
    let schema = try Schema(db)
    let shows = try schema.shows(db, selected: nil, deadline: deadline)
    let resources = shows.values.map { MCPReaderResource(id: $0.id, title: $0.title) }.sorted {
      ($0.title, $0.id) < ($1.title, $1.id)
    }
    try Task.checkCancellation()
    guard ContinuousClock.now < deadline, try ReaderPrivacy.snapshot([library]) == snapshot else {
      throw ReaderError.busy
    }
    return resources
  }

  func page(_ request: MCPScopedReadRequest) async throws -> MCPScopedPage {
    try fetch(request, key: nil)
  }

  func read(rawRecordKey: String, request: MCPScopedReadRequest) async throws
    -> NormalizedSourceRecord?
  {
    guard request.selection.canReadContent, Self.localID(rawRecordKey) != nil else { return nil }
    return try fetch(request, key: rawRecordKey).records.first
  }

  private static func localID(_ key: String) -> Int64? {
    guard let dot = key.firstIndex(of: "."), let pk = Int64(key[..<dot]), pk > 0 else { return nil }
    return pk
  }

  private struct Seek {
    let date: Double
    let id: Int64
    var token: String { "\(date.bitPattern):\(id)" }

    init(_ cursor: String?) throws {
      guard let cursor else {
        date = Double.greatestFiniteMagnitude
        id = .max
        return
      }
      let parts = cursor.split(separator: ":", omittingEmptySubsequences: false)
      guard parts.count == 2, let bits = UInt64(parts[0]), let pk = Int64(parts[1]), pk > 0
      else { throw MCPErrorPayload.cursorInvalid() }
      date = Double(bitPattern: bits)
      id = pk
      guard date.isFinite, date > 0 else { throw MCPErrorPayload.cursorInvalid() }
    }

    init(_ row: ReaderRow) throws {
      guard let date = row.double("observed"), let id = row.int("episode"), id > 0,
        date.isFinite, date > 0
      else { throw ReaderError.invalid }
      self.date = date
      self.id = id
    }
  }

  private func fetch(_ request: MCPScopedReadRequest, key: String?) throws -> MCPScopedPage {
    try request.checkDeadline()
    let selection = request.selection
    guard request.source == .podcasts, !selection.resourceIDs.isEmpty,
      selection.fields.isSubset(of: LiveScopedReaders.fields(for: .podcasts))
    else { throw ReaderError.denied }
    let snapshot = try ReaderPrivacy.snapshot([library])
    if request.cursor != nil || request.snapshot != nil {
      guard request.snapshot == snapshot else { throw MCPErrorPayload.cursorInvalid() }
    }
    let db = try ReadOnlyStore(library, deadline: request.deadline)
    let schema = try Schema(db)
    let shows = try schema.shows(db, selected: selection.resourceIDs, deadline: request.deadline)
    let rows = try schema.episodes(
      db, shows: shows.keys.sorted(), fields: selection.fields, seek: Seek(request.cursor),
      detailID: key.flatMap(Self.localID))
    var results: [NormalizedSourceRecord] = []
    var next: String?
    var seen: Set<Int64> = []
    for (offset, row) in rows.enumerated() {
      try request.checkDeadline()
      let seek = try Seek(row)
      // Both arms can emit the exact same key. Accept either copy, including when a
      // window ends on the first one. The exclusive seek skips both on the next page.
      guard row.int("latest") == 1, seen.insert(seek.id).inserted,
        let uuid = row.string("showUUID"), let show = shows[uuid],
        let record = try record(row, show: show, key: key, db: db, request: request),
        request.query.map({ record.matchesLiteralQuery($0) }) ?? true
      else { continue }
      results.append(record)
      if key != nil { break }
      if results.count == request.limit {
        if offset + 1 < rows.count || rows.count == Self.windowSize { next = seek.token }
        break
      }
    }
    if key == nil, results.count < request.limit, rows.count == Self.windowSize,
      let last = rows.last
    {
      next = try Seek(last).token
    }
    try request.checkDeadline()
    guard try ReaderPrivacy.snapshot([library]) == snapshot else { throw ReaderError.busy }
    MCPReadBudget.checks?.requireSnapshot([library], matching: snapshot)
    return MCPScopedPage(records: results, nextCursor: next, snapshot: snapshot)
  }

  private func record(
    _ row: ReaderRow, show: Show, key: String?, db: ReadOnlyStore, request: MCPScopedReadRequest
  ) throws -> NormalizedSourceRecord? {
    guard let pk = row.int("episode"), let guid = row.string("guid"), !guid.isEmpty,
      let title = row.string("title"), let observed = row.double("observed")
    else { return nil }
    let cleanTitle = ReaderPrivacy.clean(title)
    let track = row.int("track") ?? 0
    let rawKey = "\(pk)." + ReaderPrivacy.key(show.id, guid, String(track))
    guard !cleanTitle.isEmpty, key == nil || key == rawKey else { return nil }
    let lastPlayed = row.double("played").map { Date(timeIntervalSinceReferenceDate: $0) }
    let seconds = row.double("playhead").flatMap { value -> Int? in
      guard lastPlayed != nil, value.isFinite, (0...31_536_000).contains(value) else { return nil }
      return Int(value)
    }
    let saved = row.int("saved").map { $0 == 1 }
    var transcript: TruncationResult?
    if key != nil, request.selection.canReadContent,
      request.selection.fields.contains("transcripts"), track > 0
    {
      transcript = try? cachedTranscript(db, track: track, id: pk, request: request)
      try request.checkDeadline()
    }
    let snippet = [show.title, lastPlayed != nil ? "Played" : nil, saved == true ? "Saved" : nil]
      .compactMap { $0 }.joined(separator: " · ")
    return NormalizedSourceRecord(
      source: .podcasts, rawRecordKey: rawKey,
      timestamp: Date(timeIntervalSinceReferenceDate: observed),
      title: cleanTitle, snippet: snippet, hasPreview: false, searchableFields: [show.title],
      payload: .podcasts(
        show: show.title, lastPlayedAt: lastPlayed.map(MCPDateFormatting.iso8601UTC),
        positionSeconds: seconds, saved: saved, queuePosition: nil, transcriptText: transcript?.text
      ),
      resourceID: show.id, truncated: transcript?.truncated ?? false)
  }

  /// Resolve the exact current enclosure for a unique track only on an authorized detail read.
  private func cachedTranscript(
    _ db: ReadOnlyStore, track: Int64, id: Int64, request: MCPScopedReadRequest
  ) throws -> TruncationResult? {
    guard try db.hasIndex("ZMTEPISODE", prefix: ["ZSTORETRACKID"]) else { return nil }
    try db.require("ZMTEPISODE", columns: ["ZCURRENTMEDIAENCLOSURE"])
    try db.require("ZMTMEDIAENCLOSURE", columns: ["Z_PK", "ZTRANSCRIPTIDENTIFIER"])
    try Schema.requireIdentity(db, table: "ZMTMEDIAENCLOSURE")
    let visibility = try Schema.visibility(db, table: "ZMTMEDIAENCLOSURE", alias: "m")
    let inverse =
      try db.columns("ZMTMEDIAENCLOSURE").contains("ZEPISODE")
      ? "AND typeof(m.ZEPISODE) = 'integer' AND m.ZEPISODE = e.Z_PK" : ""
    let rows = try db.rows(
      """
      SELECT e.Z_PK AS episode, m.ZTRANSCRIPTIDENTIFIER AS token
      FROM ZMTEPISODE e LEFT JOIN ZMTMEDIAENCLOSURE m
      ON m.Z_PK = e.ZCURRENTMEDIAENCLOSURE AND \(visibility) \(inverse)
        AND typeof(e.ZCURRENTMEDIAENCLOSURE) = 'integer' AND e.ZCURRENTMEDIAENCLOSURE > 0
      WHERE e.ZSTORETRACKID = ? LIMIT 2
      """, [.int(track)])
    guard rows.count == 1, rows[0].int("episode") == id, let token = rows[0].string("token"),
      (1...128).contains(token.utf8.count),
      token.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
    else { return nil }
    let file = cache.appendingPathComponent("\(token)-\(track).ttml")
    let before = try ReaderPrivacy.snapshot([file])
    let data = try ReaderPrivacy.data(file, maxBytes: PodcastsTTML.maxBytes)
    let text = PodcastsTTML.text(data, deadline: request.deadline)
    guard try ReaderPrivacy.snapshot([file]) == before else { return nil }
    if text != nil { MCPReadBudget.checks?.requireSnapshot([file], matching: before) }
    return text
  }
}

extension PodcastsReader {
  private struct Show {
    let id: String
    let title: String
  }

  private struct Schema {
    let storeID: String
    let episodeVisibility: String
    let showVisibility: String
    let episodeColumns: Set<String>

    init(_ db: ReadOnlyStore) throws {
      guard db.userVersion == 0 else { throw ReaderError.unsupported }
      try db.require("Z_METADATA", columns: ["Z_UUID"])
      let stores = try db.rows("SELECT Z_UUID FROM Z_METADATA LIMIT 2")
      guard stores.count == 1, let raw = stores.first?.string("Z_UUID"),
        let storeUUID = UUID(uuidString: raw)
      else { throw ReaderError.unsupported }
      storeID = storeUUID.uuidString
      try db.require("ZMTPODCAST", columns: ["Z_PK", "ZUUID", "ZTITLE", "ZSTORECOLLECTIONID"])
      try db.require(
        "ZMTEPISODE", columns: ["Z_PK", "ZTITLE", "ZPODCASTUUID", "ZGUID", "ZSTORETRACKID"])
      try Self.requireIdentity(db, table: "ZMTPODCAST")
      try Self.requireIdentity(db, table: "ZMTEPISODE")
      guard try db.hasIndex("ZMTPODCAST", prefix: ["ZUUID"]) else { throw ReaderError.unsupported }
      episodeColumns = try db.columns("ZMTEPISODE")
      episodeVisibility = try Self.visibility(db, table: "ZMTEPISODE", alias: "e")
      showVisibility = try Self.visibility(db, table: "ZMTPODCAST", alias: "p")
    }

    static func requireIdentity(_ db: ReadOnlyStore, table: String) throws {
      let primary = try db.rows(
        "SELECT name,type FROM pragma_table_info(?) WHERE pk>0 LIMIT 2", [.text(table)])
      guard primary.count == 1, primary.first?.string("name") == "Z_PK",
        primary.first?.string("type")?.uppercased() == "INTEGER"
      else { throw ReaderError.unsupported }
    }

    static func visibility(_ db: ReadOnlyStore, table: String, alias: String) throws -> String {
      var flags: Set<String> = [
        "ZISDELETED", "ZDELETED", "ZISHIDDEN", "ZHIDDEN", "ZISLOCKED", "ZISENCRYPTED",
        "ZISRESTRICTED", "ZISEXPIRED", "ZISPRIVATE", "ZISPROTECTED", "ZISTRASHED", "ZISSENSITIVE",
      ]
      let columns = try db.columns(table)
      // The delete-played setting and cache purge time are not record tombstones.
      // Only recognize them on the corresponding tables. Unknown restrictions still fail closed.
      var metadata: Set<String> = []
      switch table {
      case "ZMTPODCAST":
        metadata.insert("ZDELETEPLAYEDEPISODES")
        flags.insert("ZISHIDDENORIMPLICITLYFOLLOWED")
      case "ZMTEPISODE":
        metadata.insert("ZLASTCACHEDELETEPURGE")
        flags.formUnion(["ZUSERDELETED", "ZFEEDDELETED"])
      default: break
      }
      for column in columns where !flags.contains(column) && !metadata.contains(column) {
        if [
          "DELET", "HIDDEN", "LOCK", "ENCRYPT", "RESTRICT", "EXPIRE", "PRIVATE", "PROTECT", "TRASH",
          "SENSITIVE",
        ]
        .contains(where: { column.contains($0) }) {
          throw ReaderError.unsupported
        }
      }
      var checks = columns.intersection(flags).sorted().map { "\(alias).\($0) = 0" }
      if columns.contains("ZVISIBLE") { checks.append("\(alias).ZVISIBLE = 1") }
      return checks.isEmpty ? "1" : checks.joined(separator: " AND ")
    }

    private func showRows(_ db: ReadOnlyStore, selected: Set<String>?) throws -> [ReaderRow] {
      if let selected {
        guard selected.count <= MCPResourceSelection.maximumSelectedResources else {
          throw ReaderError.tooLarge
        }
        let ids = selected.compactMap(PodcastsReader.localID)
        guard !ids.isEmpty else { return [] }
        return try queryShows(
          db, scope: "p.Z_PK IN (\(placeholders(ids.count)))", bindings: ids.map(ReaderValue.int))
      }

      // Only the local picker enumerates shows. Seek by the last SQL row even when its
      // title is later discarded. One final probe distinguishes exactly 4,000 from overflow.
      var rows: [ReaderRow] = []
      var after: Int64 = 0
      for _ in 0..<16 {
        let batch = try queryShows(db, scope: "p.Z_PK > ?", bindings: [.int(after)])
        rows += batch
        if batch.count < PodcastsReader.windowSize { return rows }
        guard let key = batch.last?.int("pk"), key > after else { throw ReaderError.invalid }
        after = key
      }
      guard try queryShows(db, scope: "p.Z_PK > ?", bindings: [.int(after)], limit: 1).isEmpty
      else { throw ReaderError.tooLarge }
      return rows
    }

    private func queryShows(
      _ db: ReadOnlyStore, scope: String, bindings: [ReaderValue],
      limit: Int = PodcastsReader.windowSize
    ) throws -> [ReaderRow] {
      try db.rows(
        """
        SELECT p.Z_PK AS pk, p.ZUUID AS uuid, p.ZSTORECOLLECTIONID AS catalog, p.ZTITLE AS title
        FROM ZMTPODCAST p WHERE \(scope) AND \(showVisibility)
        AND typeof(p.ZSTORECOLLECTIONID) = 'integer' AND p.ZSTORECOLLECTIONID > 0
        AND length(CAST(p.ZTITLE AS BLOB)) BETWEEN 1 AND 4096
        AND length(CAST(p.ZUUID AS BLOB)) BETWEEN 1 AND 128
        AND NOT EXISTS (SELECT 1 FROM ZMTPODCAST q WHERE q.ZUUID = p.ZUUID AND q.Z_PK <> p.Z_PK)
        ORDER BY p.Z_PK LIMIT \(limit)
        """, bindings)
    }

    func shows(
      _ db: ReadOnlyStore, selected: Set<String>?, deadline: ContinuousClock.Instant
    ) throws -> [String: Show] {
      var result: [String: Show] = [:]
      for row in try showRows(db, selected: selected) {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw ReaderError.busy }
        guard let pk = row.int("pk"), pk > 0, let uuid = row.string("uuid"), !uuid.contains("\0"),
          let catalog = row.int("catalog"), catalog > 0, let title = row.string("title")
        else { continue }
        let id = "\(pk)." + ReaderPrivacy.key("podcasts", storeID, uuid, String(catalog))
        guard selected?.contains(id) ?? true else { continue }
        let clean = ReaderPrivacy.clean(title)
        if !clean.isEmpty { result[uuid] = Show(id: id, title: clean) }
      }
      return result
    }

    enum SavedIndex { case date, flag, unused }

    @discardableResult
    func requireActivity(_ db: ReadOnlyStore, fields: Set<String>) throws -> SavedIndex {
      let playback = fields.contains("playback")
      let saved = fields.contains("saved")
      guard playback || saved else { throw ReaderError.unsupported }
      if playback {
        guard episodeColumns.isSuperset(of: ["ZLASTDATEPLAYED", "ZPLAYHEAD"]),
          try db.hasIndex("ZMTEPISODE", prefix: ["ZLASTDATEPLAYED"])
        else { throw ReaderError.unsupported }
      }
      guard saved else { return .unused }
      guard episodeColumns.isSuperset(of: ["ZISBOOKMARKED", "ZLASTBOOKMARKEDDATE"])
      else { throw ReaderError.unsupported }
      if try db.hasIndex("ZMTEPISODE", prefix: ["ZLASTBOOKMARKEDDATE"]) { return .date }
      if try db.hasIndex("ZMTEPISODE", prefix: ["ZISBOOKMARKED"]) { return .flag }
      throw ReaderError.unsupported
    }

    func episodes(
      _ db: ReadOnlyStore, shows: [String], fields: Set<String>, seek: Seek, detailID: Int64?
    ) throws -> [ReaderRow] {
      let savedIndex = try requireActivity(db, fields: fields)
      guard !shows.isEmpty else { return [] }
      let playback = fields.contains("playback")
      let saved = fields.contains("saved")
      let playedDate = "e.ZLASTDATEPLAYED"
      let savedDate = "e.ZLASTBOOKMARKEDDATE"
      let validDate = { (date: String) in
        "typeof(\(date)) IN ('integer','real') AND \(date) > 0 AND \(date) <= ?1"
      }
      let played = playback ? "(\(validDate(playedDate)))" : "0"
      let bookmarked = saved ? "(e.ZISBOOKMARKED = 1 AND \(validDate(savedDate)))" : "0"
      let playedField = playback ? "CASE WHEN \(played) THEN \(playedDate) END" : "NULL"
      let position = playback ? "e.ZPLAYHEAD" : "NULL"
      let savedField =
        saved ? "CASE WHEN e.ZISBOOKMARKED IN (0,1) THEN e.ZISBOOKMARKED END" : "NULL"
      let maxDate = Date().timeIntervalSinceReferenceDate + 86_400
      var bindings: [ReaderValue] = [.real(maxDate), .int(detailID ?? seek.id)]
      if detailID == nil { bindings.append(.real(seek.date)) }
      let showIDs = shows.indices.map { "?\($0 + bindings.count + 1)" }.joined(separator: ",")
      bindings += shows.map(ReaderValue.text)
      let relationship =
        episodeColumns.contains("ZPODCAST")
        ? """
        typeof(e.ZPODCAST) = 'integer' AND EXISTS (
          SELECT 1 FROM ZMTPODCAST p WHERE p.Z_PK = e.ZPODCAST
            AND p.ZUUID = e.ZPODCASTUUID COLLATE BINARY)
        """ : "1"
      var queries: [String] = []
      // Each index seeks to the same exclusive boundary. Keep permission and activity
      // predicates inside each stream, but project the winner instead of filtering it:
      // SQLite can then stop the merge at the shared candidate limit even if one index
      // contains only older copies. Skipped candidates still advance the cursor.
      for date in [playback ? playedDate : nil, saved ? savedDate : nil].compactMap({ $0 }) {
        var conditions = [
          "e.ZPODCASTUUID IN (\(showIDs))", relationship, episodeVisibility,
          "length(CAST(e.ZTITLE AS BLOB)) BETWEEN 1 AND 4096",
          "length(CAST(e.ZGUID AS BLOB)) BETWEEN 1 AND 4096",
          date == playedDate ? played : bookmarked,
        ]
        var latest = "1"
        if playback && saved {
          let other = date == playedDate ? bookmarked : played
          let otherDate = date == playedDate ? savedDate : playedDate
          latest = "CASE WHEN \(other) AND \(date) < \(otherDate) THEN 0 ELSE 1 END"
        }
        conditions.insert(detailID == nil ? "(\(date), e.Z_PK) < (?3, ?2)" : "e.Z_PK = ?2", at: 0)
        if savedIndex == .flag, date == savedDate, detailID == nil {
          // A flag index selects bookmarks but cannot seek in date order. Check only the
          // authorized candidates in this transaction before sorting. Never truncate by rowid.
          let overflow = try db.rows(
            """
            SELECT 1 FROM ZMTEPISODE e WHERE \(conditions.joined(separator: " AND "))
            LIMIT 1 OFFSET 8192
            """, bindings)
          guard overflow.isEmpty else { throw MCPErrorPayload.resultTooLarge() }
        }
        queries.append(
          """
          SELECT e.Z_PK AS episode, e.ZPODCASTUUID AS showUUID, e.ZSTORETRACKID AS track,
            e.ZGUID AS guid, e.ZTITLE AS title, \(date) AS observed, \(playedField) AS played,
            \(position) AS playhead, \(savedField) AS saved, \(latest) AS latest
          FROM ZMTEPISODE e WHERE \(conditions.joined(separator: " AND "))
          """)
      }
      let sql =
        queries.joined(separator: " UNION ALL ")
        + " ORDER BY observed DESC, episode DESC LIMIT \(PodcastsReader.windowSize)"
      return try db.rows(sql, bindings)
    }

    private func placeholders(_ count: Int) -> String {
      Array(repeating: "?", count: count).joined(separator: ",")
    }
  }
}
