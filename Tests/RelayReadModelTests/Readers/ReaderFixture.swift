import Foundation
import SQLite3

@testable import RelayReadModel

enum ReaderFixture {
  static func database(_ url: URL, _ sql: String) throws {
    var connection: OpaquePointer?
    let result = sqlite3_open(url.path, &connection)
    defer { sqlite3_close(connection) }
    guard result == SQLITE_OK, sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK else {
      throw ReaderError.invalid
    }
  }

  static func request(
    _ source: MCPSource, ids: Set<String>, fields: Set<String> = [], full: Bool = false,
    query: String? = nil, cursor: String? = nil, snapshot: String? = nil, limit: Int = 10,
    contacts: Bool = false
  ) -> MCPScopedReadRequest {
    MCPScopedReadRequest(
      source: source,
      selection: MCPResourceSelection(resourceIDs: ids, fields: fields, canReadContent: full),
      contactsAllowed: contacts, query: query, cursor: cursor, snapshot: snapshot, limit: limit)
  }
}
