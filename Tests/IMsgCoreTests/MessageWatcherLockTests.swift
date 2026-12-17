#if os(macOS)
  import Foundation
  import SQLite
  import Testing

  @testable import IMsgCore

  // SQLite locks belong to the process. A second Connection in this test process
  // could miss an accidental unlock, so probe with an independent SQLite process.
  private func writerIsBlocked(at path: String) throws -> Bool {
    let probe = Process()
    let errors = Pipe()
    probe.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
    probe.arguments = ["-batch", "-init", "/dev/null", path, "BEGIN IMMEDIATE;"]
    probe.standardInput = FileHandle.nullDevice
    probe.standardOutput = FileHandle.nullDevice
    probe.standardError = errors
    try probe.run()
    probe.waitUntilExit()
    let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    if probe.terminationStatus == 0 { return false }
    try #require(message.contains("database is locked"))
    return true
  }

  private func observedFiles(_ directory: URL) throws -> [String] {
    let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    var handles: [String] = []
    for name in names {
      var target = stat()
      guard lstat(directory.appendingPathComponent(name).path, &target) == 0 else { continue }
      for fd: Int32 in 0..<min(getdtablesize(), 4096) {
        var item = stat()
        guard fstat(fd, &item) == 0 else { continue }
        if item.st_dev == target.st_dev && item.st_ino == target.st_ino { handles.append(name) }
      }
    }
    return handles.sorted()
  }

  @Test(.timeLimit(.minutes(1)), arguments: ["DELETE", "WAL"])
  func messageWatcherStopPreservesSQLiteLocks(journal: String) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let path = root.appendingPathComponent("chat.db").path
    let db = try Connection(path)
    let mode = try db.scalar("PRAGMA journal_mode = \(journal)") as? String
    try #require(mode?.uppercased() == journal)
    try db.execute("CREATE TABLE scratch (n INTEGER)")
    let fixture = try WatcherTestDatabase.makeMutableStore(path: path)
    try #require(try !writerIsBlocked(at: path))
    try db.execute("BEGIN IMMEDIATE")
    defer { try? db.execute("ROLLBACK") }

    let before = try observedFiles(root)
    let signal = WatcherPollSignal()
    let watcher = MessageWatcher(store: fixture.store) {
      Task { await signal.signal() }
    }
    let stream = watcher.stream(configuration: .init(fallbackPollInterval: nil))
    let reader = Task { await drainWatcher(stream) }
    await signal.wait()
    defer { reader.cancel() }
    let active = try observedFiles(root)
    try #require(before.contains("chat.db"))
    if journal == "WAL" { try #require(before.contains("chat.db-shm")) }
    #expect(
      active.filter { $0 == "chat.db" || $0 == "chat.db-shm" }
        == before.filter { $0 == "chat.db" || $0 == "chat.db-shm" })
    try #require(try writerIsBlocked(at: path))
    reader.cancel()
    _ = await reader.value
    // Dispatch source cancellation handlers run asynchronously after termination.
    let deadline = ContinuousClock.now + .seconds(2)
    while try observedFiles(root) != before && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(try observedFiles(root) == before)
    #expect(try writerIsBlocked(at: path))
  }

  @Test(.timeLimit(.minutes(1)), arguments: ["WAL", "DELETE", "TRUNCATE", "PERSIST"])
  func messageWatcherReceivesCommitsWithoutPolling(journal: String) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let path = root.appendingPathComponent("chat.db").path
    let writer = try Connection(path)
    writer.busyTimeout = 2
    let actual = try writer.scalar("PRAGMA journal_mode = \(journal)") as? String
    try #require(actual?.uppercased() == journal)
    _ = try WatcherTestDatabase.makeMutableStore(path: path, connection: writer)
    // DELETE creates its journal only at write time. A relative path therefore
    // requires the directory watch even when polling is explicitly disabled.
    let depth =
      URL(fileURLWithPath: FileManager.default.currentDirectoryPath).pathComponents.count - 1
    let relative = String(repeating: "../", count: depth) + String(path.dropFirst())
    let store = try MessageStore(path: journal == "DELETE" ? relative : path)
    let signal = WatcherPollSignal()
    let watcher = MessageWatcher(store: store) { Task { await signal.signal() } }
    let stream = watcher.stream(
      sinceRowID: 1, configuration: .init(debounceInterval: 0.02, fallbackPollInterval: nil))
    await signal.wait()
    try writer.transaction {
      try writer.run(
        """
        INSERT INTO message (ROWID, handle_id, text, date, is_from_me, service)
        VALUES (2, 1, 'journal commit', 800000000000000000, 0, 'iMessage')
        """)
      try writer.run("INSERT INTO chat_message_join VALUES (1, 2)")
    }
    let message = try await nextMessage(from: stream, timeoutNanoseconds: 3_000_000_000)
    #expect(message?.rowID == 2)
    #expect(message?.text == "journal commit")
  }

  @Test
  func messageWatcherSkipsAliasesOfSQLiteLockFiles() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try files.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: root) }
    let db = root.appendingPathComponent("chat.db")
    try Data().write(to: db)
    let paths = SQLiteWatch.journals(for: db.path)
    try files.createSymbolicLink(atPath: paths[0], withDestinationPath: db.path)
    try files.linkItem(atPath: db.path, toPath: paths[1])
    for path in paths + [db.path] {
      let fd = SQLiteWatch.openJournal(path)
      if fd >= 0 { close(fd) }
      #expect(fd == -1)
    }
  }

  @Test
  func messageWatcherRearmsSidecarAfterRotation() async throws {
    let tempDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "imsg-watch-\(UUID().uuidString)",
      isDirectory: true
    )
    try FileManager.default.createDirectory(
      at: tempDirectory,
      withIntermediateDirectories: true
    )
    defer {
      try? FileManager.default.removeItem(at: tempDirectory)
    }

    let dbURL = tempDirectory.appendingPathComponent("chat.db")
    let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
    let shmURL = URL(fileURLWithPath: dbURL.path + "-shm")
    FileManager.default.createFile(atPath: dbURL.path, contents: Data())
    FileManager.default.createFile(atPath: walURL.path, contents: Data())
    FileManager.default.createFile(atPath: shmURL.path, contents: Data())

    let fixture = try WatcherTestDatabase.makeMutableStore(path: dbURL.path)
    let watcher = MessageWatcher(store: fixture.store)
    let stream = watcher.stream(
      chatID: nil,
      sinceRowID: 0,
      configuration: MessageWatcherConfiguration(
        debounceInterval: 0.01,
        fallbackPollInterval: nil,
        batchLimit: 10
      )
    )

    try await Task.sleep(nanoseconds: 100_000_000)
    try FileManager.default.moveItem(
      at: walURL,
      to: tempDirectory.appendingPathComponent("chat.db-wal.old")
    )
    FileManager.default.createFile(atPath: walURL.path, contents: Data())
    try await Task.sleep(nanoseconds: 100_000_000)

    try fixture.insertMessage(2, "rotated")
    let walHandle = try FileHandle(forWritingTo: walURL)
    try walHandle.seekToEnd()
    try walHandle.write(contentsOf: Data("x".utf8))
    try walHandle.close()

    let message = try await nextMessage(from: stream, timeoutNanoseconds: 3_000_000_000)
    #expect(message?.rowID == 2)
    #expect(message?.text == "rotated")
  }
#endif
