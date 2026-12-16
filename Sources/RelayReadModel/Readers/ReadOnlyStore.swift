import Foundation

#if canImport(SQLite3)
  import SQLite3
#else
  import SQLiteSwiftCSQLite
#endif

enum ReaderValue: Equatable {
  case int(Int64)
  case real(Double)
  case text(String)
  case blob(Data)
  case null
}

struct ReaderRow {
  fileprivate var values: [String: ReaderValue] = [:]

  func int(_ column: String) -> Int64? {
    guard case .int(let value) = values[column.uppercased()] else { return nil }
    return value
  }

  func double(_ column: String) -> Double? {
    switch values[column.uppercased()] {
    case .real(let value): value.isFinite ? value : nil
    case .int(let value): Double(value)
    default: nil
    }
  }

  func string(_ column: String) -> String? {
    guard case .text(let value) = values[column.uppercased()] else { return nil }
    return value
  }

  func data(_ column: String) -> Data? {
    guard case .blob(let value) = values[column.uppercased()] else { return nil }
    return value
  }
}

/// Discovery must hide a busy store. A scoped read must also distinguish a temporary
/// lock from a denied permission, including during the final authorization recheck.
protocol SQLiteAccessProbing: MCPScopedSourceReading {
  func probeAccess(for selection: MCPResourceSelection?) async throws -> TCCAuthorizationStatus
}

extension SQLiteAccessProbing {
  func status() async -> TCCAuthorizationStatus {
    await discoveryStatus(for: nil)
  }

  func status(for selection: MCPResourceSelection) async -> TCCAuthorizationStatus {
    await discoveryStatus(for: selection)
  }

  private func discoveryStatus(for selection: MCPResourceSelection?) async -> TCCAuthorizationStatus
  {
    do {
      return try await probeAccess(for: selection)
    } catch ReaderError.denied {
      return .denied
    } catch {
      return .restricted
    }
  }
}

/// One short-lived, non-Sendable transaction per store. An adapter supplies
/// only fixed query templates and binds all resource, cursor and item values.
final class ReadOnlyStore {
  private final class Budget {
    let end: ContinuousClock.Instant

    init(_ deadline: ContinuousClock.Instant) {
      end = min(.now.advanced(by: .milliseconds(200)), deadline)
    }

    func check() throws {
      try Task.checkCancellation()
      guard ContinuousClock.now < end else { throw ReaderError.busy }
    }
  }

  private let handle: OpaquePointer
  private let budget: Budget
  private(set) var userVersion: Int64 = 0

  init(_ url: URL, deadline: ContinuousClock.Instant = .now.advanced(by: .milliseconds(200))) throws
  {
    let budget = Budget(deadline)
    try budget.check()
    _ = try ReaderPrivacy.regularFile(url)
    var db: OpaquePointer?
    let result = sqlite3_open_v2(
      url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_PRIVATECACHE | SQLITE_OPEN_NOFOLLOW, nil)
    guard result == SQLITE_OK, let db, sqlite3_db_readonly(db, "main") == 1 else {
      sqlite3_close(db)
      throw ReaderError.denied
    }

    self.handle = db
    self.budget = budget
    try Self.checkSidecars(url, db: db)
    sqlite3_busy_timeout(db, 25)
    sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 2 * 1024 * 1024)
    sqlite3_limit(db, SQLITE_LIMIT_ATTACHED, 0)
    sqlite3_progress_handler(
      db, 500,
      { context in
        guard let context else { return 1 }
        let budget = Unmanaged<Budget>.fromOpaque(context).takeUnretainedValue()
        return Task.isCancelled || ContinuousClock.now >= budget.end ? 1 : 0
      }, Unmanaged.passUnretained(budget).toOpaque())
    try check(
      sqlite3_exec(
        db, "PRAGMA query_only=ON; PRAGMA trusted_schema=OFF; PRAGMA temp_store=MEMORY; BEGIN",
        nil, nil, nil))
    guard
      let version = try rows("SELECT user_version FROM pragma_user_version").first?.int(
        "user_version")
    else {
      throw ReaderError.unsupported
    }
    self.userVersion = version
  }

  deinit {
    sqlite3_progress_handler(handle, 0, nil, nil)
    sqlite3_close(handle)
  }

  /// SQLite may create a missing WAL or SHM even for a read-only connection
  /// when the directory is writable. Never force immutable mode on a live WAL.
  private static func checkSidecars(_ url: URL, db: OpaquePointer) throws {
    // A separate POSIX close on this inode could drop an unrelated SQLite lock.
    // Read the header through the same VFS file before preparing any statement.
    var file: UnsafeMutablePointer<sqlite3_file>?
    var header = [UInt8](repeating: 0, count: 100)
    guard sqlite3_file_control(db, "main", SQLITE_FCNTL_FILE_POINTER, &file) == SQLITE_OK,
      let file, let read = file.pointee.pMethods?.pointee.xRead,
      read(file, &header, 100, 0) == SQLITE_OK, header.starts(with: "SQLite format 3\0".utf8),
      header[18] == header[19], [1, 2].contains(header[18])
    else { throw ReaderError.unsupported }
    for suffix in ["-wal", "-shm", "-journal"] {
      let file = URL(fileURLWithPath: url.path + suffix)
      do {
        _ = try ReaderPrivacy.regularFile(file)
        guard suffix != "-journal", header[18] == 2,
          FileManager.default.isReadableFile(atPath: file.path)
        else { throw ReaderError.busy }
      } catch ReaderError.unavailable {
        if header[18] == 2 && suffix != "-journal" { throw ReaderError.busy }
      }
    }
  }

  private func check(_ result: Int32) throws {
    switch result {
    case SQLITE_OK: return
    case SQLITE_BUSY, SQLITE_LOCKED, SQLITE_INTERRUPT:
      try Task.checkCancellation()
      throw ReaderError.busy
    case SQLITE_TOOBIG: throw ReaderError.tooLarge
    case SQLITE_PERM, SQLITE_AUTH, SQLITE_READONLY, SQLITE_CANTOPEN: throw ReaderError.denied
    default: throw ReaderError.unsupported
    }
  }

  func rows(_ sql: String, _ bindings: [ReaderValue] = [], limit: Int = 250) throws -> [ReaderRow] {
    try budget.check()
    guard (1...250).contains(limit), sql.utf8.count <= 65_536,
      let verb = sql.split(whereSeparator: { $0.isWhitespace }).first?.uppercased(),
      ["SELECT", "WITH", "EXPLAIN"].contains(verb)
    else { throw ReaderError.invalid }
    var statement: OpaquePointer?
    try check(sqlite3_prepare_v2(handle, sql, -1, &statement, nil))
    guard let statement else { throw ReaderError.invalid }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_stmt_readonly(statement) == 1,
      sqlite3_bind_parameter_count(statement) == bindings.count
    else { throw ReaderError.invalid }
    for (offset, value) in bindings.enumerated() {
      try bind(value, at: Int32(offset + 1), in: statement)
    }

    var output: [ReaderRow] = []
    var remaining = 16 * 1024 * 1024
    while output.count < limit {
      try budget.check()
      let step = sqlite3_step(statement)
      if step == SQLITE_DONE { break }
      guard step == SQLITE_ROW else {
        try check(step)
        throw ReaderError.invalid
      }
      var row = ReaderRow()
      for index in 0..<sqlite3_column_count(statement) {
        guard let name = sqlite3_column_name(statement, index) else { throw ReaderError.invalid }
        let key = String(cString: name).uppercased()
        guard row.values[key] == nil else { throw ReaderError.invalid }
        row.values[key] = try value(in: statement, column: index, remaining: &remaining)
      }
      output.append(row)
    }
    try budget.check()
    return output
  }

  private func bind(_ value: ReaderValue, at index: Int32, in statement: OpaquePointer) throws {
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    switch value {
    case .int(let number): try check(sqlite3_bind_int64(statement, index, number))
    case .real(let number): try check(sqlite3_bind_double(statement, index, number))
    case .text(let text):
      guard !text.utf8.contains(0) else { throw ReaderError.invalid }
      try check(sqlite3_bind_text(statement, index, text, -1, transient))
    case .blob(let bytes):
      guard let count = Int32(exactly: bytes.count) else { throw ReaderError.tooLarge }
      try bytes.withUnsafeBytes {
        try check(sqlite3_bind_blob(statement, index, $0.baseAddress, count, transient))
      }
    case .null: try check(sqlite3_bind_null(statement, index))
    }
  }

  private func value(in stmt: OpaquePointer, column: Int32, remaining: inout Int) throws
    -> ReaderValue
  {
    let type = sqlite3_column_type(stmt, column)
    switch type {
    case SQLITE_INTEGER: return .int(sqlite3_column_int64(stmt, column))
    case SQLITE_FLOAT: return .real(sqlite3_column_double(stmt, column))
    case SQLITE_BLOB, SQLITE_TEXT:
      let count = Int(sqlite3_column_bytes(stmt, column))
      remaining -= count
      guard remaining >= 0 else { throw ReaderError.tooLarge }
      if type == SQLITE_TEXT {
        guard let ptr = sqlite3_column_text(stmt, column),
          let string = String(bytes: UnsafeBufferPointer(start: ptr, count: count), encoding: .utf8)
        else { throw ReaderError.invalid }
        return .text(string)
      }
      guard count > 0, let ptr = sqlite3_column_blob(stmt, column) else { return .blob(Data()) }
      return .blob(Data(bytes: ptr, count: count))
    default: return .null
    }
  }

  func columns(_ table: String) throws -> Set<String> {
    let definitions = try rows(
      "SELECT sql FROM main.sqlite_schema WHERE type='table' AND name=? COLLATE NOCASE",
      [.text(table)])
    guard definitions.count == 1,
      let definition = definitions.first?.string("sql"),
      definition.uppercased().hasPrefix("CREATE TABLE ")
    else { throw ReaderError.unsupported }
    // table_info hides generated columns, which could conceal a restriction
    // or derive an approved title from an unapproved body.
    let names = try rows("SELECT name,hidden FROM pragma_table_xinfo(?)", [.text(table)])
    guard !names.isEmpty, names.count < 250, names.allSatisfy({ $0.int("hidden") == 0 })
    else { throw ReaderError.unsupported }
    return Set(names.compactMap { $0.string("name")?.uppercased() })
  }

  func require(_ table: String, columns: [String]) throws {
    guard try self.columns(table).isSuperset(of: columns.map { $0.uppercased() }) else {
      throw ReaderError.unsupported
    }
  }

  func hasIndex(_ table: String, prefix: [String]) throws -> Bool {
    guard !prefix.isEmpty else { return false }
    let indexes = try rows("SELECT name FROM pragma_index_list(?) WHERE partial=0", [.text(table)])
    for index in indexes {
      guard let name = index.string("name") else { continue }
      let keys = try rows("SELECT name FROM pragma_index_info(?) ORDER BY seqno", [.text(name)])
      if keys.prefix(prefix.count).map({ $0.string("name")?.uppercased() })
        == prefix.map({ $0.uppercased() })
      {
        return true
      }
    }
    return false
  }
}

extension LiveScopedReaders {
  /// For a user-requested setup check at a known local store only.
  public static func checkDatabase(_ url: URL, table: String, columns: [String]) throws -> Bool {
    guard !table.isEmpty,
      table.utf8.allSatisfy({
        $0 == 95 || (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0)
      })
    else { throw ReaderError.invalid }
    let store = try ReadOnlyStore(url)
    try store.require(table, columns: columns)
    return try !store.rows("SELECT 1 FROM main.\"\(table)\" LIMIT 1").isEmpty
  }
}
