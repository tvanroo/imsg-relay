import Foundation
import Testing

@testable import RelayReadModel

@Suite("Scoped Safari stores")
struct SafariReaderTests {
  private func root() throws -> URL {
    let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
      .appendingPathComponent("SafariFixture-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }

  private func history(_ directory: URL, newer: Bool, title: String) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let layout = newer ? ", attributes INTEGER DEFAULT 0" : ""
    let index =
      newer
      ? "CREATE INDEX recent ON history_visits(visit_time);"
      : "CREATE INDEX visits ON history_visits(history_item, visit_time DESC);"
    try ReaderFixture.database(
      directory.appendingPathComponent("History.db"),
      """
      CREATE TABLE history_items(id INTEGER PRIMARY KEY, url TEXT NOT NULL, visit_count INTEGER NOT NULL);
      CREATE TABLE history_visits(id INTEGER PRIMARY KEY, history_item INTEGER NOT NULL,
        visit_time REAL NOT NULL, title TEXT, load_successful INTEGER DEFAULT 1,
        synthesized INTEGER DEFAULT 0, http_non_get INTEGER DEFAULT 0, redirect_destination INTEGER,
        is_private INTEGER DEFAULT 0, is_deleted INTEGER DEFAULT 0 \(layout));
      \(index)
      INSERT INTO history_items VALUES(1, 'https://someone:secret@example.org/guide?token=hiding#fragment', 3);
      INSERT INTO history_visits(id,history_item,visit_time,title) VALUES
        (1,1,600000000,'First'),(2,1,600000000,'\(title)'),(3,1,600000001,'https://example.org/secret-path');
      INSERT INTO history_visits(id,history_item,visit_time,title,is_private,is_deleted) VALUES
        (4,1,600000002,'Private sentinel',1,0),(5,1,600000003,'Deleted sentinel',0,1);
      """)
  }

  @Test("History layouts seek by ordered keys, enforce profile boundaries and recheck eligibility")
  func histories() async throws {
    let directory = try root()
    defer { try? FileManager.default.removeItem(at: directory) }
    try history(directory, newer: true, title: "Public article")
    try history(
      directory.appendingPathComponent("Profiles/\(UUID().uuidString)"), newer: false,
      title: "Outside profile")
    let reader = SafariReader(roots: [directory])
    let resources = try await reader.resources()
    #expect(resources.count == 2)
    #expect(resources.allSatisfy { $0.requiredField == "history" })
    let primary = try #require(resources.first { $0.title.hasPrefix("Default") })
    let secondary = try #require(resources.first { $0.id != primary.id })
    let search = ReaderFixture.request(.safari, ids: [primary.id], fields: ["history"])
    let page = try await reader.page(search)
    #expect(page.records.map(\.title) == ["example.org", "Public article", "First"])
    #expect(page.records.first?.timestamp == Date(timeIntervalSinceReferenceDate: 600_000_001))
    let article = try #require(page.records.first { $0.title == "Public article" })
    guard case .safari(_, _, let hiddenPath, _) = article.payload else {
      Issue.record("Unexpected record type")
      return
    }
    #expect(hiddenPath == nil)
    #expect(try await reader.read(rawRecordKey: article.rawRecordKey, request: search) == nil)
    for marker in [
      "Private sentinel", "Deleted sentinel", "secret-path", "someone", "hiding", "fragment",
      "Outside profile",
    ] {
      let request = ReaderFixture.request(
        .safari, ids: [primary.id], fields: ["history"], query: marker)
      #expect(try await reader.page(request).records.isEmpty)
    }
    let other = ReaderFixture.request(.safari, ids: [secondary.id], fields: ["history"], full: true)
    #expect(
      try await reader.page(other).records.map(\.title) == [
        "example.org", "Outside profile", "First",
      ])
    #expect(try await reader.read(rawRecordKey: article.rawRecordKey, request: other) == nil)
    let full = ReaderFixture.request(
      .safari, ids: [primary.id], fields: ["history"], full: true, limit: 2)
    let detail = try await reader.read(rawRecordKey: article.rawRecordKey, request: full)
    guard case .safari(let kind, let domain, let destination, let visited) = detail?.payload else {
      Issue.record("Missing detail")
      return
    }
    #expect(kind == "history")
    #expect(domain == "example.org")
    #expect(destination == "https://example.org/guide")
    #expect(visited != nil)
    let first = try await reader.page(full)
    let cursor: String = try #require(first.nextCursor)
    let continuation = ReaderFixture.request(
      .safari, ids: [primary.id], fields: ["history"], full: true,
      cursor: cursor, snapshot: first.snapshot)
    #expect(try await reader.page(continuation).records.map(\.title) == ["First"])
    try ReaderFixture.database(
      directory.appendingPathComponent("History.db"),
      "UPDATE history_visits SET is_deleted=1 WHERE id=2")
    #expect(try await reader.read(rawRecordKey: article.rawRecordKey, request: full) == nil)
    await #expect(throws: MCPErrorPayload.cursorInvalid()) { try await reader.page(continuation) }
  }

  @Test("Cloud tabs require a matching active device and independent consent")
  func cloudTabs() async throws {
    let directory = try root()
    defer { try? FileManager.default.removeItem(at: directory) }
    try ReaderFixture.database(
      directory.appendingPathComponent("CloudTabs.db"),
      """
      CREATE TABLE cloud_tab_devices(device_uuid TEXT PRIMARY KEY, device_name TEXT);
      CREATE TABLE cloud_tabs(device_uuid TEXT, tab_uuid TEXT, title TEXT, url TEXT,
        is_private BOOLEAN, is_showing_reader BOOLEAN, is_pinned BOOLEAN);
      INSERT INTO cloud_tab_devices VALUES('d','Hidden device');
      INSERT INTO cloud_tabs VALUES
        ('d','a','Allowed','https://example.org',0,0,0),
        ('d','b','Private','https://example.org',1,0,0),
        ('d','c','Unknown','https://example.org',NULL,0,0),
        ('other','d','Orphan','https://example.org',0,0,0);
      """)
    let reader = SafariReader(roots: [directory])
    let resources = try await reader.resources()
    let resource = try #require(resources.first)
    let request = ReaderFixture.request(.safari, ids: [resource.id], fields: ["tabs"], full: true)
    let result = try await reader.page(request)
    #expect(result.records.map(\.title) == ["Allowed"])
    #expect(result.records.allSatisfy { !$0.matchesLiteralQuery("Hidden device") })
    let outOfScope = ReaderFixture.request(.safari, ids: [resource.id], fields: ["history"])
    await #expect(throws: ReaderError.unavailable) { try await reader.page(outOfScope) }
  }

  @Test(
    "Bookmarks and Reading List are separately authorized and invalidate on replacement",
    arguments: [false, true])
  func saved(binary: Bool) async throws {
    let directory = try root()
    defer { try? FileManager.default.removeItem(at: directory) }
    let plist = directory.appendingPathComponent("Bookmarks.plist")
    func write(_ title: String) throws {
      let list: [String: Any] = [
        "WebBookmarkType": "WebBookmarkTypeList", "Title": "com.apple.ReadingList",
        "Children": [
          [
            "WebBookmarkType": "WebBookmarkTypeLeaf", "URLString": "https://example.org/resume",
            "ReadingList": ["DateAdded": Date(timeIntervalSinceReferenceDate: 600_000_000)],
            "URIDictionary": ["title": title],
          ] as [String: Any]
        ],
      ]
      let leaf: [String: Any] = [
        "WebBookmarkType": "WebBookmarkTypeLeaf", "URLString": "https://example.org/bookmark",
        "URIDictionary": ["title": "Other category"],
      ]
      let root: [String: Any] = [
        "WebBookmarkFileVersion": 1, "WebBookmarkType": "WebBookmarkTypeList",
        "Children": [leaf, list],
      ]
      let data = try PropertyListSerialization.data(
        fromPropertyList: root, format: binary ? .binary : .xml, options: 0)
      try data.write(to: plist, options: .atomic)
    }
    try write("Read later")
    let reader = SafariReader(roots: [directory])
    let resources = try await reader.resources()
    #expect(resources.count == 2)
    let list = try #require(resources.first { $0.title.contains("Reading List") })
    #expect(list.requiredField == "reading_list")
    let all = Set(resources.map(\.id))
    let reading = ReaderFixture.request(.safari, ids: all, fields: ["reading_list"], full: true)
    let page = try await reader.page(reading)
    #expect(page.records.map(\.title) == ["Read later"])
    let record = try #require(page.records.first)
    #expect(record.resourceID == list.id)
    let bookmarks = ReaderFixture.request(.safari, ids: all, fields: ["bookmarks"], full: true)
    #expect(try await reader.page(bookmarks).records.map(\.title) == ["Other category"])
    #expect(try await reader.read(rawRecordKey: record.rawRecordKey, request: bookmarks) == nil)
    try write("New article")
    #expect(try await reader.read(rawRecordKey: record.rawRecordKey, request: reading) == nil)
    #expect(try await reader.page(reading).records.map(\.title) == ["New article"])
  }

  @Test("Refuse missing indexes, unrecognized privacy flags, and unsupported store versions")
  func unsupported() async throws {
    let directory = try root()
    defer { try? FileManager.default.removeItem(at: directory) }
    try history(directory, newer: true, title: "Visible")
    let reader = SafariReader(roots: [directory])
    let store = directory.appendingPathComponent("History.db")
    try ReaderFixture.database(store, "PRAGMA user_version=999")
    await #expect(throws: ReaderError.unsupported) { try await reader.resources() }
    try ReaderFixture.database(store, "PRAGMA user_version=0; DROP INDEX recent")
    await #expect(throws: ReaderError.unsupported) { try await reader.resources() }
    try ReaderFixture.database(
      store,
      """
      CREATE INDEX recent ON history_visits(visit_time);
      ALTER TABLE history_visits ADD COLUMN privacy_state TEXT
      """)
    await #expect(throws: ReaderError.unsupported) { try await reader.resources() }
  }

  @Test("Continue a bounded empty search window instead of rescanning the same visits")
  func largeWindow() async throws {
    let directory = try root()
    defer { try? FileManager.default.removeItem(at: directory) }
    try history(directory, newer: true, title: "Only target")
    let reader = SafariReader(roots: [directory])
    let store = directory.appendingPathComponent("History.db")
    try ReaderFixture.database(
      store,
      """
      WITH RECURSIVE items(value) AS (SELECT 1 UNION ALL SELECT value+1 FROM items WHERE value<250)
      INSERT INTO history_visits(history_item,visit_time,title)
      SELECT 1,600100000+value,'Recent' FROM items
      """)
    let resources = try await reader.resources()
    let id = try #require(resources.first).id
    let search = ReaderFixture.request(.safari, ids: [id], fields: ["history"], query: "target")
    let page = try await reader.page(search)
    #expect(page.records.isEmpty)
    let cursor: String = try #require(page.nextCursor)
    let next = ReaderFixture.request(
      .safari, ids: [id], fields: ["history"], query: "target",
      cursor: cursor, snapshot: page.snapshot)
    #expect(try await reader.page(next).records.map(\.title) == ["Only target"])
  }

  @Test("Only HTTP(S) and conservative article paths survive")
  func destination() {
    for path in [
      "/login/abc", "/verify/a", "/%2Fencoded", "/%zz", "/magic-link", "/a/../b",
      "/token/abc", "/abcd1234", "/file@example.org", "/thisisalongopaquecredentialpath",
    ] {
      #expect(SafariDestination("https://example.org" + path)?.sanitized == "https://example.org")
    }
    for url in [
      "data:text/plain,bad", "file:///tmp/test", "javascript:alert(1)", "https://bad\\@example.org",
    ] {
      #expect(SafariDestination(url) == nil)
    }
  }
}

extension SafariReaderTests {
  @Test("A hidden twin suppresses only its own tab and a move invalidates the old reference")
  func tabIdentity() async throws {
    let directory = try root()
    defer { try? FileManager.default.removeItem(at: directory) }
    let db = directory.appendingPathComponent("CloudTabs.db")
    try ReaderFixture.database(
      db,
      """
      CREATE TABLE cloud_tab_devices(device_uuid TEXT, is_private INTEGER);
      CREATE INDEX devices ON cloud_tab_devices(device_uuid);
      CREATE TABLE cloud_tabs(device_uuid TEXT, tab_uuid TEXT, title TEXT, url TEXT,
        is_private BOOLEAN, is_showing_reader BOOLEAN, is_pinned BOOLEAN);
      INSERT INTO cloud_tab_devices VALUES('d',0),('e',0),('e',1),('f',0);
      INSERT INTO cloud_tabs VALUES
        ('d','a','Visible','https://example.org',0,0,0),
        ('d','b','Ambiguous','https://example.org',0,0,0),
        ('d','b','Hidden','https://example.org',1,0,0),
        ('e','c','Hidden device','https://example.org',0,0,0);
      """)
    let reader = SafariReader(roots: [directory])
    let resources = try await reader.resources()
    let id = try #require(resources.first?.id)
    let request = ReaderFixture.request(.safari, ids: [id], fields: ["tabs"], full: true)
    let records = try await reader.page(request).records
    #expect(records.map(\.title) == ["Visible"])
    let old = try #require(records.first { $0.title == "Visible" })
    try ReaderFixture.database(db, "UPDATE cloud_tabs SET device_uuid='f' WHERE tab_uuid='a'")
    #expect(try await reader.read(rawRecordKey: old.rawRecordKey, request: request) == nil)
    #expect(try await reader.page(request).records.map(\.title) == ["Visible"])
    try ReaderFixture.database(
      db, "ALTER TABLE cloud_tab_devices ADD COLUMN sensitivity_state INTEGER")
    #expect(await reader.status(for: request.selection) != .authorized)
    await #expect(throws: ReaderError.unsupported) { try await reader.page(request) }
  }

  @Test("Discovery rechecks selected schemas and rejects unknown categories")
  func scope() async throws {
    let directory = try root()
    defer { try? FileManager.default.removeItem(at: directory) }
    try history(directory, newer: true, title: "Visible")
    let reader = SafariReader(roots: [directory])
    let resources = try await reader.resources()
    let id = try #require(resources.first?.id)
    let mixed = ReaderFixture.request(.safari, ids: [id], fields: ["history", "unexpected"])
    #expect(await reader.status(for: mixed.selection) != .authorized)
    await #expect(throws: ReaderError.denied) { try await reader.page(mixed) }
    let request = ReaderFixture.request(.safari, ids: [id], fields: ["history"])
    #expect(await reader.status(for: request.selection) == .authorized)
    try ReaderFixture.database(
      directory.appendingPathComponent("History.db"),
      "ALTER TABLE history_visits ADD COLUMN protection_state INTEGER")
    #expect(await reader.status(for: request.selection) != .authorized)
    await #expect(throws: ReaderError.unsupported) { try await reader.page(request) }
  }

  @Test(
    "Nested privacy markers block saved links and oversized replacements cannot serve old hits",
    arguments: [false, true])
  func metadata(binary: Bool) async throws {
    let directory = try root()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("Bookmarks.plist")
    func leaf(_ name: String) -> [String: Any] {
      [
        "WebBookmarkType": "WebBookmarkTypeLeaf", "URLString": "https://example.org",
        "URIDictionary": ["title": name],
      ]
    }
    var hidden = leaf("Hidden")
    hidden["URIDictionary"] = ["title": "Hidden", "Info": [["IsPrivate": true]]] as [String: Any]
    let folder: [String: Any] = [
      "WebBookmarkType": "WebBookmarkTypeList",
      "Children": [leaf("Protected")], "IsProtected": true,
    ]
    let tree: [String: Any] = [
      "WebBookmarkType": "WebBookmarkTypeList", "WebBookmarkFileVersion": 1,
      "Children": [leaf("Allowed"), hidden, folder],
    ]
    let data = try PropertyListSerialization.data(
      fromPropertyList: tree, format: binary ? .binary : .xml, options: 0)
    try data.write(to: file)
    let reader = SafariReader(roots: [directory])
    let resources = try await reader.resources()
    let id = try #require(resources.first { $0.requiredField == "bookmarks" }?.id)
    let request = ReaderFixture.request(.safari, ids: [id], fields: ["bookmarks"])
    #expect(try await reader.page(request).records.map(\.title) == ["Allowed"])
    try Data(count: 8 * 1024 * 1024 + 1).write(to: file, options: .atomic)
    #expect(await reader.status(for: request.selection) != .authorized)
    await #expect(throws: ReaderError.tooLarge) { try await reader.page(request) }
    try data.write(to: file, options: .atomic)
    #expect(try await reader.page(request).records.map(\.title) == ["Allowed"])
  }
}

extension SafariReaderTests {
  @Test("Background indexing never combines two assistants' permissions")
  func backgroundSelections() async throws {
    let one = try root()
    defer { try? FileManager.default.removeItem(at: one) }
    let two = try root()
    defer { try? FileManager.default.removeItem(at: two) }
    let reader = SafariReader(roots: [one, two])
    func id(_ root: URL, _ kind: SafariKind) throws -> String {
      try #require(SafariStore(directory: root, kind: kind, title: "")?.id)
    }
    let first = try id(one, .bookmarks)
    let second = try id(two, .readingList)
    let other = try id(two, .bookmarks)
    let a = MCPAssistantIdentity.local(token: UUID().uuidString)
    let b = MCPAssistantIdentity.local(token: UUID().uuidString)
    var policy = MCPPolicySnapshot(local: [.safari])
    policy.localAssistants = ["a": a, "b": b]
    try policy.setLocalSelections(
      [.safari: .init(resourceIDs: [first, second], fields: ["bookmarks"], canReadContent: false)],
      for: a)
    try policy.setLocalSelections(
      [.safari: .init(resourceIDs: [other], fields: ["reading_list"], canReadContent: false)],
      for: b)
    #expect(reader.approvedSavedStores(policy).map(\.id) == [first])
    try policy.setLocalSelections([:], for: a)
    #expect(reader.approvedSavedStores(policy).isEmpty)
    try policy.setLocalSelections(
      [.safari: .init(resourceIDs: [second], fields: ["reading_list"], canReadContent: false)],
      for: b)
    #expect(reader.approvedSavedStores(policy).map(\.id) == [second])
    policy.local = []
    #expect(reader.approvedSavedStores(policy).isEmpty)
  }

  @Test("Bookmark and metadata budgets are separate and bounded")
  func titledLibrary() async throws {
    let directory = try root()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("Bookmarks.plist")
    let leaf: [String: Any] = [
      "WebBookmarkType": "WebBookmarkTypeLeaf", "URLString": "https://example.org",
      "URIDictionary": ["title": "Sample"],
    ]
    let store = try #require(SafariStore(directory: directory, kind: .readingList, title: "List"))
    let index = SafariBookmarkIndex()
    func write(_ count: Int) throws {
      let root: [String: Any] = [
        "WebBookmarkType": "WebBookmarkTypeList", "WebBookmarkFileVersion": 1,
        "Children": Array(repeating: leaf, count: count),
      ]
      try PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0)
        .write(to: file, options: .atomic)
    }
    // Counting the root gives exactly 20,000 bookmark nodes.
    try write(19_999)
    let records = try await index.entries(store, deadline: .now.advanced(by: .seconds(5)))
    #expect(records.isEmpty)
    try write(20_000)
    await #expect(throws: ReaderError.tooLarge) {
      try await index.entries(store, deadline: .now.advanced(by: .seconds(5)))
    }
  }
}
