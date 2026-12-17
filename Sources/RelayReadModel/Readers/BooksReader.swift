import Foundation

/// Apple Books metadata and independent, selected annotation fields. Never opens an asset file.
struct BooksReader: SQLiteAccessProbing {
  private let locations: BooksLocations

  init(
    documents: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
      "Library/Containers/com.apple.iBooksX/Data/Documents", isDirectory: true)
  ) {
    locations = BooksLocations(documents: documents)
  }

  func probeAccess(for selection: MCPResourceSelection?) async throws -> TCCAuthorizationStatus {
    let deadline = min(MCPReadBudget.cutoff, .now.advanced(by: .milliseconds(200)))
    let library: Input
    do {
      library = try Input("BKLibrary", locations)
    } catch ReaderError.unavailable {
      return .notDetermined
    }
    let store = try BooksStore(library.url, annotations: false, deadline: deadline)
    guard let selection else {
      try library.verify(locations)
      return .authorized
    }
    guard !selection.resourceIDs.isEmpty, !selection.exceedsLimit(for: .books),
      !selection.fields.isEmpty,
      selection.fields.isSubset(of: LiveScopedReaders.fields(for: .books))
    else { return .restricted }
    // Probe only approved asset keys. A title grant works independently of annotations.
    let books = try selectedBooks(store, selection.resourceIDs)
    guard !books.isEmpty else { return .restricted }
    if !selection.fields.contains("library") {
      guard books.contains(where: { !$0.1.hasSuffix("-none") }) else { return .restricted }
      let input = try Input("AEAnnotation", locations)
      let annotations = try BooksStore(input.url, annotations: true, deadline: deadline)
      guard !annotationBooks(books, annotations).isEmpty else { return .restricted }
      try input.verify(locations)
    }
    try library.verify(locations)
    return .authorized
  }

  // Verify both file versions and the active store. Another generation can appear
  // during a migration without changing the original SQLite database or its WAL.
  private struct Input: Sendable {
    let name: String
    let url: URL
    let version: String

    init(_ name: String, _ locations: BooksLocations) throws {
      self.name = name
      url = try locations.locate(name)
      version = try ReaderPrivacy.snapshot([url])
    }

    func verify(_ locations: BooksLocations) throws {
      try Task.checkCancellation()
      guard try locations.locate(name) == url, try ReaderPrivacy.snapshot([url]) == version else {
        throw ReaderError.busy
      }
    }
  }

  func resources() async throws -> [MCPReaderResource] {
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(900))
    let input = try Input("BKLibrary", locations)
    let library = try BooksStore(input.url, annotations: false, deadline: deadline)
    // A grant created with no verified annotation store cannot start serving annotations
    // silently when an annotation store later appears.
    let annotationInput = try? Input("AEAnnotation", locations)
    let annotations = annotationInput.flatMap {
      try? BooksStore($0.url, annotations: true, deadline: deadline)
    }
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
    if let before {
      let extra = try library.assets(before: before)
      guard extra.before == nil, extra.books.isEmpty else { throw ReaderError.tooLarge }
    }
    try input.verify(locations)
    if annotations != nil { try annotationInput?.verify(locations) }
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
    let deadline = min(request.deadline, .now.advanced(by: .milliseconds(200)))
    let library = try Input("BKLibrary", locations)
    let store = try BooksStore(library.url, annotations: false, deadline: deadline)
    let books = try selectedBooks(store, selection.resourceIDs)
    var inputs = [library]
    var annotations: BooksStore?
    if kinds.contains(where: { $0 != .book }), books.contains(where: { !$0.1.hasSuffix("-none") }) {
      do {
        let input = try Input("AEAnnotation", locations)
        annotations = try BooksStore(input.url, annotations: true, deadline: deadline)
        inputs.append(input)
      } catch let error as ReaderError {
        // A mixed list can still show titles. A note, highlight or annotation-only
        // request must never fall back to a book. Preserve transient failures.
        guard kinds.contains(.book), [.denied, .unavailable, .unsupported].contains(error)
        else { throw error }
      }
    }
    let snapshot = ReaderPrivacy.key(inputs.map(\.version).joined(separator: ":"))
    if key == nil, request.cursor != nil || request.snapshot != nil {
      guard request.snapshot == snapshot else { throw MCPErrorPayload.cursorInvalid() }
    }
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
    if let annotations {
      let approved = annotationBooks(books, annotations)
      if !approved.isEmpty {
        candidates += try entries(
          annotations, books: approved, kinds: kinds, start: start, key: key,
          includeText: selection.canReadContent)
      }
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
    for input in inputs {
      try input.verify(locations)
      MCPReadBudget.checks?.requireInput { [locations] in try input.verify(locations) }
    }
    try request.checkDeadline()
    return MCPScopedPage(records: output, nextCursor: next, snapshot: snapshot)
  }
}

extension BooksReader {
  private func annotationBooks(
    _ books: [(BooksAsset, String)], _ store: BooksStore
  ) -> [(BooksAsset, String)] {
    let suffix = "-" + ReaderPrivacy.key(store.uuid)
    return books.filter { $0.1 == $0.0.resource + suffix }
  }

  private func selectedBooks(
    _ library: BooksStore, _ resources: Set<String>
  ) throws -> [(BooksAsset, String)] {
    var selected = [Int64: [String]]()
    for resource in resources {
      let fields = resource.split(separator: "-", omittingEmptySubsequences: false)
      guard fields.count == 3, let pk = Int64(fields[0]), pk > 0 else {
        throw ReaderError.denied
      }
      selected[pk, default: []].append(resource)
    }
    guard !selected.isEmpty else { return [] }
    return try library.assets(keys: Array(selected.keys)).books.compactMap { asset in
      // An obsolete grant can share a row number with an explicitly selected replacement.
      // Require a unique match for the actual library and asset, never the row alone.
      let matches = selected[asset.pk]?.filter { $0.hasPrefix(asset.resource + "-") }
      guard matches?.count == 1, let id = matches?.first else { return nil }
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
    let assets = books.map { ReaderValue.text($0.0.id) }
    // Apple's UUID index uses binary comparison. In addition to probing both
    // standard spellings below, withhold any noncanonical mixed-case UUIDs
    // on the selected books, including conflicting deletion records.
    let unusual = try store.db.rows(
      """
      SELECT lower(ZANNOTATIONUUID) AS conflict FROM ZAEANNOTATION
      WHERE ZANNOTATIONASSETID IN (\(placeholders))
        AND length(CAST(ZANNOTATIONUUID AS BLOB)) = 36
        AND ZANNOTATIONUUID GLOB '*[a-f]*' AND ZANNOTATIONUUID GLOB '*[A-F]*'
      LIMIT 129
      """, assets)
    guard unusual.count <= 128 else { throw ReaderError.unsupported }
    let conflicts = try unusual.map { row -> ReaderValue in
      guard let uuid = row.string("conflict"), !uuid.utf8.contains(0) else {
        throw ReaderError.unsupported
      }
      return .text(uuid)
    }
    let exclude =
      conflicts.isEmpty
      ? ""
      : "AND lower(ZANNOTATIONUUID) NOT IN ("
        + Array(repeating: "?", count: conflicts.count).joined(separator: ",") + ")"
    var arguments = [ReaderValue]()
    var queries = [String]()
    var projections = [String]()
    for kind in kinds {
      guard let column = kind.column else { continue }
      if includeText { projections.append("WHEN \(kind.rawValue) THEN a.\(column)") }
      var condition = ""
      arguments += assets + conflicts
      if let key {
        condition = "AND Z_PK = ?"
        arguments.append(.int(key.pk))
      } else {
        condition = "AND (ZANNOTATIONMODIFICATIONDATE, Z_PK, \(kind.rawValue)) < (?, ?, ?)"
        arguments += [.real(start.date), .int(start.pk), .int(start.kind.rawValue)]
      }
      let eligible = """
        FROM ZAEANNOTATION AS entry
        WHERE ZANNOTATIONASSETID IN (\(placeholders)) AND \(store.visibility) \(exclude)
          AND Z_PK > 0 AND ZANNOTATIONTYPE = 2 AND ZANNOTATIONMODIFICATIONDATE >= 0
          AND ZANNOTATIONMODIFICATIONDATE < 4000000000
          AND typeof(ZANNOTATIONMODIFICATIONDATE) IN ('integer','real')
          AND typeof(ZANNOTATIONUUID) = 'text' AND instr(ZANNOTATIONUUID, char(0)) = 0
          AND typeof(\(column)) = 'text' AND length(CAST(\(column) AS BLOB)) BETWEEN 1 AND 65536
          AND length(CAST(ZANNOTATIONUUID AS BLOB)) BETWEEN 1 AND 256
          AND NOT EXISTS (
            SELECT 1 FROM ZAEANNOTATION AS sibling
            WHERE sibling.Z_PK != entry.Z_PK AND sibling.ZANNOTATIONUUID IN (
              entry.ZANNOTATIONUUID, upper(entry.ZANNOTATIONUUID), lower(entry.ZANNOTATIONUUID)
            )
          )
        """
      // The shipping store indexes the asset ID, but not modification time.
      // Bound each authorized kind before sorting, independently of any cursor.
      if key == nil {
        let overflow = try store.db.rows(
          "SELECT 1 \(eligible) LIMIT 1 OFFSET 8192", assets + conflicts)
        guard overflow.isEmpty else { throw MCPErrorPayload.resultTooLarge() }
      }
      queries.append(
        """
        SELECT Z_PK AS pk,ZANNOTATIONASSETID AS asset,ZANNOTATIONUUID AS uuid,
               ZANNOTATIONMODIFICATIONDATE AS modified,\(kind.rawValue) AS kind
        \(eligible) \(condition)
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
