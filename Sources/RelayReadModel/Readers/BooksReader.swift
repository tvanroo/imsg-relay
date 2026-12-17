import Foundation

/// Apple Books metadata and independent, selected annotation fields. Never opens an asset file.
struct BooksReader: MCPScopedSourceReading {
  private let locations: BooksLocations

  init(
    documents: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
      "Library/Containers/com.apple.iBooksX/Data/Documents", isDirectory: true)
  ) {
    locations = BooksLocations(documents: documents)
  }

  func status() async -> TCCAuthorizationStatus {
    do {
      return ReaderPrivacy.status([try locations.locate("BKLibrary")])
    } catch ReaderError.denied {
      return .denied
    } catch ReaderError.unavailable {
      return .notDetermined
    } catch {
      return .restricted
    }
  }

  func resources() async throws -> [MCPReaderResource] {
    let libraryURL = try locations.locate("BKLibrary")
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(900))
    let snapshot = try ReaderPrivacy.snapshot([libraryURL])
    let library = try BooksStore(libraryURL, annotations: false, deadline: deadline)
    // A grant created with no verified annotation store cannot start serving annotations
    // silently when an annotation store later appears.
    let annotations = try? BooksStore(
      locations.locate("AEAnnotation"), annotations: true, deadline: deadline)
    let suffix = annotations.map { ReaderPrivacy.key($0.uuid) } ?? "none"
    // This is local configuration, outside the MCP path. Do not silently drop
    // older books when a library has more than a single page of titles.
    var assets: [BooksAsset] = []
    var before: Int64?
    for _ in 0..<16 {
      try Task.checkCancellation()
      let batch = try library.assets(before: before)
      assets += batch.books
      before = batch.before
      if before == nil { break }
    }
    guard before == nil else { throw ReaderError.tooLarge }
    guard try ReaderPrivacy.snapshot([libraryURL]) == snapshot else { throw ReaderError.busy }
    return assets.map { asset in
      let title = asset.author.isEmpty ? asset.title : "\(asset.title) — \(asset.author)"
      return MCPReaderResource(id: asset.resource + "-" + suffix, title: title)
    }.sorted { ($0.title, $0.id) < ($1.title, $1.id) }
  }

  func page(_ request: MCPScopedReadRequest) async throws -> MCPScopedPage {
    try fetch(request, key: nil)
  }

  func read(rawRecordKey: String, request: MCPScopedReadRequest) async throws
    -> NormalizedSourceRecord?
  {
    guard request.selection.canReadContent, let key = DetailKey(rawRecordKey),
      request.selection.fields.contains(key.kind.field)
    else { return nil }
    return try fetch(request, key: key).records.first
  }

  private enum Kind: Int64, CaseIterable {
    case book, highlight, note

    var field: String {
      switch self {
      case .book: "library"
      case .highlight: "highlights"
      case .note: "notes"
      }
    }

    var column: String? {
      switch self {
      case .book: nil
      case .highlight: "ZANNOTATIONSELECTEDTEXT"
      case .note: "ZANNOTATIONNOTE"
      }
    }
  }

  private struct DetailKey {
    let kind: Kind
    let pk: Int64
    let raw: String

    init?(_ raw: String) {
      let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
      guard parts.count == 3, let code = Int64(parts[0]), let kind = Kind(rawValue: code),
        let pk = Int64(parts[1]), pk > 0
      else { return nil }
      self.kind = kind
      self.pk = pk
      self.raw = raw
    }
  }

  private struct Position: Comparable {
    let date: Double
    let pk: Int64
    let kind: Kind

    var token: String { "\(date.bitPattern):\(pk):\(kind.rawValue)" }

    static func < (lhs: Self, rhs: Self) -> Bool {
      (lhs.date, lhs.pk, lhs.kind.rawValue) < (rhs.date, rhs.pk, rhs.kind.rawValue)
    }

    static func start(_ cursor: String?) throws -> Self {
      guard let cursor else { return Self(date: 4_000_000_000, pk: .max, kind: .note) }
      let parts = cursor.split(separator: ":", omittingEmptySubsequences: false)
      guard parts.count == 3, let bits = UInt64(parts[0]),
        (0..<4_000_000_000).contains(Double(bitPattern: bits)),
        let pk = Int64(parts[1]), pk > 0, let value = Int64(parts[2]),
        let kind = Kind(rawValue: value)
      else { throw MCPErrorPayload.cursorInvalid() }
      return Self(date: Double(bitPattern: bits), pk: pk, kind: kind)
    }
  }

  private struct Entry {
    let asset: BooksAsset
    let resource: String
    let position: Position
    let identity: String
    let body: String?

    var raw: String {
      "\(position.kind.rawValue).\(position.pk)." + ReaderPrivacy.key(resource, identity)
    }

    func record(text: String?) -> NormalizedSourceRecord {
      let kind = String(describing: position.kind)
      let detail = MCPBooksDetail(
        id: "", when: nil, title: asset.title, author: asset.author, kind: kind,
        highlight: position.kind == .highlight ? text : nil,
        note: position.kind == .note ? text : nil, chapter: nil)
      let snippet = [detail.author, kind].filter { !$0.isEmpty }.joined(separator: " · ")
      return NormalizedSourceRecord(
        source: .books, rawRecordKey: raw,
        timestamp: Date(timeIntervalSinceReferenceDate: position.date),
        title: detail.title, snippet: snippet, hasPreview: false,
        searchableFields: [detail.highlight, detail.note].compactMap { $0 },
        payload: .books(
          author: detail.author, kind: kind, highlight: detail.highlight,
          note: detail.note, chapter: nil),
        resourceID: resource, truncated: detail.truncated)
    }
  }

  private func fetch(_ request: MCPScopedReadRequest, key: DetailKey?) throws -> MCPScopedPage {
    try request.checkDeadline()
    let selection = request.selection
    guard request.source == .books, !selection.fields.isEmpty, !selection.resourceIDs.isEmpty,
      selection.fields.isSubset(of: LiveScopedReaders.fields(for: .books))
    else { throw ReaderError.denied }
    guard selection.resourceIDs.count <= MCPResourceSelection.maximumSelectedResources else {
      throw ReaderError.tooLarge
    }
    let kinds = Kind.allCases.filter {
      selection.fields.contains($0.field) && (key == nil || key?.kind == $0)
    }
    let start = try Position.start(key == nil ? request.cursor : nil)
    let libraryURL = try locations.locate("BKLibrary")
    var urls = [libraryURL]
    if kinds.contains(where: { $0 != .book }) { urls.append(try locations.locate("AEAnnotation")) }
    let snapshot = try ReaderPrivacy.snapshot(urls)
    if key == nil, let expected = request.snapshot, expected != snapshot {
      throw MCPErrorPayload.cursorInvalid()
    }
    let deadline = min(request.deadline, .now.advanced(by: .milliseconds(200)))
    let library = try BooksStore(libraryURL, annotations: false, deadline: deadline)
    let annotations =
      urls.count == 2 ? try BooksStore(urls[1], annotations: true, deadline: deadline) : nil
    let books = try selectedBooks(library, selection.resourceIDs, annotations)
    var candidates = [Entry]()
    if kinds.contains(.book) {
      for (book, resource) in books {
        let position = Position(date: book.modified, pk: book.pk, kind: .book)
        if position < start, key == nil || key?.pk == book.pk {
          candidates.append(
            Entry(
              asset: book, resource: resource, position: position, identity: book.resource,
              body: nil))
        }
      }
    }
    if let annotations, !books.isEmpty {
      candidates += try entries(
        annotations, books: books, kinds: kinds, start: start, key: key,
        includeText: selection.canReadContent)
    }
    candidates.sort { $0.position > $1.position }
    var output = [NormalizedSourceRecord]()
    var next: String?
    for (offset, entry) in candidates.prefix(250).enumerated() {
      try request.checkDeadline()
      guard key == nil || key?.raw == entry.raw else { continue }
      let clean = entry.body.map(ReaderPrivacy.clean)
      let record = entry.record(text: clean?.isEmpty == true ? nil : clean)
      if key != nil || request.query.map({ record.matchesLiteralQuery($0) }) ?? true {
        output.append(record)
      }
      if key == nil, output.count == request.limit || offset == 249 {
        if offset + 1 < candidates.count || candidates.count >= 250 { next = entry.position.token }
        break
      }
    }
    try request.checkDeadline()
    MCPReadBudget.checks?.requireSnapshot(urls, matching: snapshot)
    guard try ReaderPrivacy.snapshot(urls) == snapshot else { throw ReaderError.busy }
    return MCPScopedPage(records: output, nextCursor: next, snapshot: snapshot)
  }

  private func selectedBooks(
    _ library: BooksStore, _ resources: Set<String>, _ annotations: BooksStore?
  ) throws -> [(BooksAsset, String)] {
    var selected = [Int64: String]()
    for resource in resources {
      let fields = resource.split(separator: "-", omittingEmptySubsequences: false)
      guard fields.count == 3, let pk = Int64(fields[0]), pk > 0, selected[pk] == nil else {
        throw ReaderError.denied
      }
      if let annotations, String(fields[2]) != ReaderPrivacy.key(annotations.uuid) { continue }
      selected[pk] = resource
    }
    guard !selected.isEmpty else { return [] }
    return try library.assets(keys: Array(selected.keys)).books.compactMap { asset in
      guard let id = selected[asset.pk], id.hasPrefix(asset.resource + "-") else { return nil }
      return (asset, id)
    }
  }

  /// Each SQL projection references just the authorized field. An annotation with both
  /// a quote and a note produces distinct entries with independent detail keys.
  private func entries(
    _ store: BooksStore, books: [(BooksAsset, String)], kinds: [Kind], start: Position,
    key: DetailKey?, includeText: Bool
  ) throws -> [Entry] {
    let placeholders = Array(repeating: "?", count: books.count).joined(separator: ",")
    var arguments = [ReaderValue]()
    var queries = [String]()
    var projections = [String]()
    for kind in kinds {
      guard let column = kind.column else { continue }
      if includeText { projections.append("WHEN \(kind.rawValue) THEN a.\(column)") }
      var condition = ""
      arguments += books.map { .text($0.0.id) }
      if let key {
        condition = "AND Z_PK = ?"
        arguments.append(.int(key.pk))
      } else {
        condition = "AND (ZANNOTATIONMODIFICATIONDATE, Z_PK, \(kind.rawValue)) < (?, ?, ?)"
        arguments += [.real(start.date), .int(start.pk), .int(start.kind.rawValue)]
      }
      queries.append(
        """
        SELECT Z_PK AS pk,ZANNOTATIONASSETID AS asset,ZANNOTATIONUUID AS uuid,
               ZANNOTATIONMODIFICATIONDATE AS modified,\(kind.rawValue) AS kind
        FROM ZAEANNOTATION
        WHERE ZANNOTATIONASSETID IN (\(placeholders)) AND \(store.visibility)
          AND Z_PK > 0 AND ZANNOTATIONTYPE = 2 AND ZANNOTATIONMODIFICATIONDATE >= 0
          AND typeof(ZANNOTATIONMODIFICATIONDATE) IN ('integer','real')
          AND typeof(ZANNOTATIONUUID) = 'text'
          AND typeof(\(column)) = 'text' AND length(CAST(\(column) AS BLOB)) BETWEEN 1 AND 65536
          AND length(CAST(ZANNOTATIONUUID AS BLOB)) BETWEEN 1 AND 256 \(condition)
        """)
    }
    let candidates =
      queries.joined(separator: " UNION ALL ")
      + " ORDER BY modified DESC,pk DESC,kind DESC LIMIT 250"
    // Select only approved text columns, only after bounding the metadata window.
    // Joining by the verified primary key keeps all body reads in one statement.
    let sql: String
    if projections.isEmpty {
      sql = candidates
    } else {
      sql = """
        WITH selected AS MATERIALIZED (\(candidates))
        SELECT s.*, CASE s.kind \(projections.joined(separator: " ")) END AS body
        FROM selected AS s JOIN ZAEANNOTATION AS a ON a.Z_PK = s.pk
        """
    }
    let rows = try store.db.rows(sql, arguments)
    let byID = Dictionary(grouping: books, by: { Data($0.0.id.utf8) })
    return rows.compactMap { row in
      guard let id = row.string("asset"), let matches = byID[Data(id.utf8)], matches.count == 1,
        let pk = row.int("pk"), pk > 0, let uuid = row.string("uuid"), !uuid.isEmpty,
        let code = row.int("kind"), let kind = Kind(rawValue: code),
        let date = row.double("modified"), (0..<4_000_000_000).contains(date)
      else { return nil }
      let position = Position(date: date, pk: pk, kind: kind)
      return Entry(
        asset: matches[0].0, resource: matches[0].1, position: position, identity: uuid,
        body: row.string("body"))
    }
  }
}
