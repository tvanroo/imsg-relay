#if os(macOS)
  import CoreGraphics
  import CoreText
  import Foundation
  import PDFKit
  import Testing

  @testable import RelayReadModel

  @Suite("Approved folder reads")
  struct FoldersReaderTests {
    private final class Roots: Sendable {
      let directory: URL
      let vault: URL
      let other: URL
      let openings = Counter()

      final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func add(_ count: Int) { lock.withLock { value += count } }
        var active: Int { lock.withLock { value } }
      }

      init() throws {
        // Use a real directory path, not Darwin's /var symlink.
        directory = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        vault = directory.appendingPathComponent("First")
        other = directory.appendingPathComponent("Other")
        try FileManager.default.createDirectory(
          at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        for root in [vault, other] {
          try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        }
      }

      deinit { try? FileManager.default.removeItem(at: directory) }

      func reader(
        spotlight: @escaping @Sendable (URL, ContinuousClock.Instant) -> [[String]]? = { _, _ in nil
        }
      ) -> FoldersReader {
        let access = FoldersAccess { bookmark in
          guard bookmark == Data([1]) || bookmark == Data([2]) else { throw ReaderError.invalid }
          self.openings.add(1)
          return .init(url: bookmark == Data([1]) ? self.vault : self.other) {
            self.openings.add(-1)
          }
        }
        return FoldersReader(access: access, spotlight: spotlight)
      }
    }

    private func request(
      id: String = "one", full: Bool = false, query: String? = nil, cursor: String? = nil,
      snapshot: String? = nil, limit: Int = 10
    ) -> MCPScopedReadRequest {
      MCPScopedReadRequest(
        source: .folders,
        selection: MCPResourceSelection(
          resourceIDs: [id], bookmarks: ["one": Data([1]), "two": Data([2])],
          canReadContent: full),
        query: query, cursor: cursor, snapshot: snapshot, limit: limit,
        deadline: .now.advanced(by: .seconds(5)))
    }

    @Test func readOnlyBookmarkRoundTrip() async throws {
      let roots = try Roots()
      defer { withExtendedLifetime(roots) {} }
      try Data("demo".utf8).write(to: roots.vault.appendingPathComponent("Read this.txt"))
      let bookmark = try roots.vault.bookmarkData(
        options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
        includingResourceValuesForKeys: nil, relativeTo: nil)
      let id = UUID().uuidString
      let selection = MCPResourceSelection(
        resourceIDs: [id], bookmarks: [id: bookmark], canReadContent: true)
      let persisted = try JSONEncoder().encode(selection)
      let restored = try JSONDecoder().decode(MCPResourceSelection.self, from: persisted)
      let request = MCPScopedReadRequest(
        source: .folders, selection: restored, deadline: .now.advanced(by: .seconds(5)))
      #expect(await FoldersReader().status(for: restored) == .authorized)
      let page = try await FoldersReader().page(request)
      #expect(page.records.count == 1)
      let key = try #require(page.records.first?.rawRecordKey)
      let detail = try await FoldersReader().read(rawRecordKey: key, request: request)
      #expect(detail?.payload == .folders(format: "text", text: "demo", pageRange: nil))
    }

    @Test func queuedFolderReplyRechecksReturnedFilesAndReleasesScopes() async throws {
      let roots = try Roots()
      let reader = roots.reader()
      let file = roots.vault.appendingPathComponent("Journal.md")
      let other = roots.vault.appendingPathComponent("Another.md")
      try Data("visible".utf8).write(to: file)
      try Data("unmatched".utf8).write(to: other)
      let list = MCPAuthorizationChecks()
      let page = try await MCPReadBudget.$checks.withValue(list) {
        try await reader.page(request(query: "Journal"))
      }
      let item = try #require(page.records.first)
      let detail = MCPAuthorizationChecks()
      let result = try await MCPReadBudget.$checks.withValue(detail) {
        try await reader.read(rawRecordKey: item.rawRecordKey, request: request(full: true))
      }
      #expect(result != nil)
      #expect(roots.openings.active == 0)
      try Data("different".utf8).write(to: other, options: .atomic)
      try await list.verify()
      try await detail.verify()
      #expect(roots.openings.active == 0)
      try FileManager.default.moveItem(
        at: file, to: roots.other.appendingPathComponent("Journal.md"))
      for checks in [list, detail] {
        await #expect(throws: MCPErrorPayload.serviceUnavailable()) { try await checks.verify() }
        #expect(roots.openings.active == 0)
      }
    }

    @Test func scopeAndIdentity() async throws {
      let roots = try Roots()
      let reader = roots.reader()
      let first = roots.vault.appendingPathComponent("Journal.md")
      let second = roots.other.appendingPathComponent("Journal.md")
      try Data("first body ![[Other/Journal]]".utf8).write(to: first)
      try Data("second body".utf8).write(to: second)
      #expect(await reader.status() == .notDetermined)
      #expect(await reader.status(for: request().selection) == .authorized)
      #expect(try await reader.page(request(query: "body")).records.isEmpty)
      let page = try await reader.page(request(query: "Journal"))
      let item = try #require(page.records.first)
      #expect(item.title == "Journal")
      #expect(item.resourceID == "one")
      #expect(item.payload == .folders(format: "markdown", text: nil, pageRange: nil))
      #expect(try await reader.read(rawRecordKey: item.rawRecordKey, request: request()) == nil)
      #expect(
        try await reader.read(
          rawRecordKey: item.rawRecordKey, request: request(id: "two", full: true)) == nil)
      let detail = try await reader.read(
        rawRecordKey: item.rawRecordKey, request: request(full: true))
      #expect(detail?.payload == .folders(format: "markdown", text: "first body", pageRange: nil))
      try Data("replacement".utf8).write(to: first, options: .atomic)
      #expect(
        try await reader.read(rawRecordKey: item.rawRecordKey, request: request(full: true)) == nil)
      #expect(roots.openings.active == 0)
    }

    @Test func noImplicitOrExpiredRoot() async throws {
      let roots = try Roots()
      let reader = roots.reader()
      let missing = MCPResourceSelection(resourceIDs: ["one"])
      #expect(await reader.status(for: missing) == .denied)
      let stale = MCPResourceSelection(resourceIDs: ["one"], bookmarks: ["one": Data([77])])
      #expect(await reader.status(for: stale) == .restricted)
      await #expect(throws: ReaderError.invalid) {
        try await reader.page(MCPScopedReadRequest(source: .folders, selection: stale))
      }
      #expect(roots.openings.active == 0)
    }

    @Test func containment() async throws {
      let roots = try Roots()
      let manager = FileManager.default
      let other = roots.other.appendingPathComponent("escape.txt")
      try Data("hidden".utf8).write(to: other)
      try manager.createSymbolicLink(
        at: roots.vault.appendingPathComponent("linked.txt"), withDestinationURL: other)
      try manager.linkItem(at: other, to: roots.vault.appendingPathComponent("hard.txt"))
      try manager.createSymbolicLink(
        at: roots.vault.appendingPathComponent("link"), withDestinationURL: roots.other)
      try Data("secret".utf8).write(to: roots.vault.appendingPathComponent(".hidden.txt"))
      try Data(count: (1 << 20) + 1).write(to: roots.vault.appendingPathComponent("large.txt"))
      let package = roots.vault.appendingPathComponent("Sample.app")
      try manager.createDirectory(at: package, withIntermediateDirectories: false)
      try Data("secret".utf8).write(to: package.appendingPathComponent("internal.txt"))
      try Data("valid".utf8).write(to: roots.vault.appendingPathComponent("public.txt"))
      let reader = roots.reader { _, _ in
        [
          ["..", "Other", "escape.txt"], ["/escape.txt"], ["link", "escape.txt"], ["hard.txt"],
          ["linked.txt"],
          ["Sample.app", "internal.txt"], [".hidden.txt"], ["large.txt"], ["public.txt"],
        ]
      }
      #expect(try await reader.page(request()).records.map(\.title) == ["public"])
      #expect(try await roots.reader().page(request()).records.map(\.title) == ["public"])
      #expect(roots.openings.active == 0)
    }

    @Test func offlineResumption() async throws {
      let roots = try Roots()
      let nested = roots.vault.appendingPathComponent("Nested")
      try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
      for i in 0..<305 {
        try Data("sample".utf8).write(to: nested.appendingPathComponent("item-\(i).txt"))
      }
      let reader = roots.reader()
      let first = try await reader.page(request(query: "absent"))
      #expect(first.records.isEmpty)
      #expect(first.nextCursor != nil)
      var seen = Set<String>()
      var next: String?
      var snapshot: String?
      for _ in 0..<15 {
        let page = try await reader.page(request(cursor: next, snapshot: snapshot, limit: 25))
        #expect(page.records.count <= 25)
        for item in page.records { #expect(seen.insert(item.rawRecordKey).inserted) }
        next = page.nextCursor
        snapshot = page.snapshot
        if next == nil { break }
      }
      #expect(seen.count == 305)
      #expect(next == nil)
      #expect(roots.openings.active == 0)
    }

    @Test func redactMetadataAndBody() async throws {
      let roots = try Roots()
      let reader = roots.reader()
      try Data("safe body".utf8).write(
        to: roots.vault.appendingPathComponent("Verification code 512342.txt"))
      try Data("verification code 512342".utf8).write(
        to: roots.vault.appendingPathComponent("Inbox.txt"))
      let page = try await reader.page(request())
      #expect(page.records.map(\.title) == ["Inbox"])
      let key = try #require(page.records.first?.rawRecordKey)
      let item = try await reader.read(rawRecordKey: key, request: request(full: true))
      #expect(item?.payload == .folders(format: "text", text: nil, pageRange: nil))
    }

    @Test func revokedIDsChangedSnapshotAndDeadline() async throws {
      let roots = try Roots()
      let reader = roots.reader()
      for name in ["First.md", "Second.md"] {
        try Data("fixture".utf8).write(to: roots.vault.appendingPathComponent(name))
      }
      let page = try await reader.page(request(limit: 1))
      let cursor = try #require(page.nextCursor)
      let key = try #require(page.records.first?.rawRecordKey)
      let noRoots = MCPResourceSelection(resourceIDs: [], canReadContent: true)
      let revoked = MCPScopedReadRequest(source: .folders, selection: noRoots)
      #expect(try await reader.read(rawRecordKey: key, request: revoked) == nil)
      let invalid = request(cursor: cursor, snapshot: "wrong")
      await #expect(throws: MCPErrorPayload.cursorInvalid()) {
        try await reader.page(invalid)
      }
      let expired = MCPScopedReadRequest(
        source: .folders, selection: request().selection, deadline: .now)
      await #expect(throws: MCPErrorPayload.serviceUnavailable()) {
        try await reader.page(expired)
      }
      #expect(roots.openings.active == 0)
    }

    @Test func pdfPrivacyAndBounds() async throws {
      let roots = try Roots()
      try pdf(pages: 11).write(to: roots.vault.appendingPathComponent("Readable.pdf"))
      try pdf(pages: 1, text: false).write(to: roots.vault.appendingPathComponent("Scan.pdf"))
      try pdf(pages: 1, encrypted: true).write(
        to: roots.vault.appendingPathComponent("Protected.pdf"))
      let reader = roots.reader()
      let page = try await reader.page(request())
      #expect(page.records.map(\.title).sorted() == ["Readable", "Scan"])
      for record in page.records {
        let detail = try await reader.read(
          rawRecordKey: record.rawRecordKey, request: request(full: true))
        guard case .folders("pdf", let text, let range) = detail?.payload else {
          Issue.record("Expected a PDF detail")
          continue
        }
        if record.title == "Scan" {
          #expect(text == nil)
          #expect(range == "1-1")
        } else {
          #expect(detail?.truncated == true)
          #expect(text?.contains("Page 10") == true)
          #expect(text?.contains("Page 11") == false)
          #expect(range == "1-10")
        }
      }
      #expect(roots.openings.active == 0)
    }

    private func pdf(pages: Int, text: Bool = true, encrypted: Bool = false) throws -> Data {
      let bytes = NSMutableData()
      let destination = try #require(CGDataConsumer(data: bytes))
      var bounds = CGRect(x: 0, y: 0, width: 400, height: 300)
      let options = encrypted ? [kCGPDFContextOwnerPassword: "fixture-only"] as CFDictionary : nil
      let context = try #require(CGContext(consumer: destination, mediaBox: &bounds, options))
      let font = CTFontCreateWithName("Helvetica" as CFString, 14, nil)
      for index in 1...pages {
        context.beginPDFPage(nil)
        if text {
          let line = NSAttributedString(
            string: "Page \(index)",
            attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
          context.textPosition = CGPoint(x: 60, y: 80)
          CTLineDraw(CTLineCreateWithAttributedString(line), context)
        }
        context.endPDFPage()
      }
      context.closePDF()
      return bytes as Data
    }
  }

  extension FoldersReaderTests {
    @Test func changedRootWithSameLeafRequiresNewSearch() async throws {
      let roots = try Roots()
      let reader = roots.reader()
      let manager = FileManager.default
      let child = roots.vault.appendingPathComponent("Nested")
      try manager.createDirectory(at: child, withIntermediateDirectories: false)
      try Data("fixture".utf8).write(to: child.appendingPathComponent("Note.md"))
      let checks = MCPAuthorizationChecks()
      let page = try await MCPReadBudget.$checks.withValue(checks) {
        try await reader.page(request())
      }
      let key = try #require(page.records.first?.rawRecordKey)
      let moved = roots.directory.appendingPathComponent("Previous")
      try manager.moveItem(at: roots.vault, to: moved)
      try manager.createDirectory(at: roots.vault, withIntermediateDirectories: false)
      try manager.moveItem(at: moved.appendingPathComponent("Nested"), to: child)
      #expect(try await reader.read(rawRecordKey: key, request: request(full: true)) == nil)
      await #expect(throws: MCPErrorPayload.serviceUnavailable()) { try await checks.verify() }
      #expect(roots.openings.active == 0)
    }

    @Test func changedBookmarkInvalidatesOldItemsAndPages() async throws {
      let roots = try Roots()
      let reader = FoldersReader(
        access: FoldersAccess { _ in .init(url: roots.vault, release: {}) },
        spotlight: { _, _ in [["A.txt"], ["B.txt"]] })
      for name in ["A.txt", "B.txt"] {
        try Data("fixture".utf8).write(to: roots.vault.appendingPathComponent(name))
      }
      let first = try await reader.page(request(limit: 1))
      let cursor = try #require(first.nextCursor)
      let key = try #require(first.records.first?.rawRecordKey)
      var changed = request(full: true).selection
      changed.bookmarks["one"] = Data([3])
      let replacement = MCPScopedReadRequest(source: .folders, selection: changed)
      #expect(try await reader.read(rawRecordKey: key, request: replacement) == nil)
      let stale = MCPScopedReadRequest(
        source: .folders, selection: changed, cursor: cursor, snapshot: first.snapshot)
      await #expect(throws: MCPErrorPayload.cursorInvalid()) { try await reader.page(stale) }
      let fresh = try await reader.page(replacement)
      let newKey = try #require(fresh.records.first?.rawRecordKey)
      #expect(try await reader.read(rawRecordKey: newKey, request: replacement) != nil)
    }

    @Test func malformedGrantCannotRead() async throws {
      let roots = try Roots()
      let reader = roots.reader()
      try Data("fixture".utf8).write(to: roots.vault.appendingPathComponent("Note.md"))
      let page = try await reader.page(request())
      let key = try #require(page.records.first?.rawRecordKey)
      var grant = request(full: true).selection
      grant.fields = ["unexpected"]
      let malformed = MCPScopedReadRequest(source: .folders, selection: grant)
      #expect(await reader.status(for: grant) == .denied)
      await #expect(throws: ReaderError.denied) { try await reader.page(malformed) }
      #expect(try await reader.read(rawRecordKey: key, request: malformed) == nil)
      #expect(roots.openings.active == 0)
    }

    @Test func nestedRootInPackageAndHiddenAncestorAreRejected() async throws {
      let roots = try Roots()
      defer { withExtendedLifetime(roots) {} }
      for name in ["Archive.app", "Invisible"] {
        let parent = roots.directory.appendingPathComponent(name)
        let child = parent.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        if name == "Invisible" {
          try #require(chflags(parent.path, UInt32(UF_HIDDEN)) == 0)
        }
        let access = FoldersAccess { _ in .init(url: child, release: {}) }
        let reader = FoldersReader(access: access, spotlight: { _, _ in nil })
        #expect(await reader.status(for: request().selection) == .denied)
      }
    }

    @Test func stableSpotlightNominations() async throws {
      let roots = try Roots()
      for name in ["B.md", "A.md", "Unsafe\nname.md"] {
        try Data("fixture".utf8).write(to: roots.vault.appendingPathComponent(name))
      }
      let reader = roots.reader { _, _ in
        [["B.md"], ["Unsafe\nname.md"], ["A.md"], ["B.md"]]
      }
      #expect(try await reader.page(request()).records.map(\.title) == ["A", "B"])
      for nominations in [[], Array(repeating: ["B.md"], count: 251)] {
        let fallback = roots.reader { _, _ in nominations }
        #expect(try await fallback.page(request()).records.map(\.title).sorted() == ["A", "B"])
      }
      #expect(roots.openings.active == 0)
    }
  }

  extension FoldersReaderTests {
    @Test func statusDoesNotWaitForAnUnrelatedSearch() async throws {
      let roots = try Roots()
      let started = AsyncStream<Void>.makeStream()
      let release = DispatchSemaphore(value: 0)
      let slow = roots.reader { _, _ in
        started.continuation.yield(())
        _ = release.wait(timeout: .now() + 3)
        return nil
      }
      let search = request()
      let job = Task {
        defer { started.continuation.finish() }
        _ = try await slow.page(search)
      }
      var events = started.stream.makeAsyncIterator()
      let running = await events.next() != nil
      try #require(running)
      let approved = await roots.reader().status(for: request(id: "two").selection)
      release.signal()
      try await job.value
      #expect(approved == .authorized)
      #expect(roots.openings.active == 0)
    }

    @Test func slowBookmarkCannotBlockAnotherConnection() async throws {
      let roots = try Roots()
      let started = AsyncStream<Void>.makeStream()
      let cleaned = AsyncStream<Bool>.makeStream()
      let release = DispatchSemaphore(value: 0)
      let reader = FoldersReader(
        access: FoldersAccess { data in
          if data == Data([1]) {
            started.continuation.yield(())
            let signalled = release.wait(timeout: .now() + 3) == .success
            return .init(url: roots.vault) {
              cleaned.continuation.yield(signalled)
              cleaned.continuation.finish()
            }
          }
          return .init(url: roots.other, release: {})
        })
      let slow = request().selection
      let job = Task {
        defer { started.continuation.finish() }
        return await reader.status(for: slow)
      }
      var events = started.stream.makeAsyncIterator()
      let running = await events.next() != nil
      try #require(running)
      let ready = await reader.status(for: request(id: "two").selection)
      let timedOut = await job.value
      release.signal()
      #expect(ready == .authorized)
      #expect(timedOut == .denied)
      let watchdog = Task {
        try await Task.sleep(for: .seconds(3))
        cleaned.continuation.finish()
      }
      defer { watchdog.cancel() }
      var cleanup = cleaned.stream.makeAsyncIterator()
      let closedAfterSignal = await cleanup.next()
      #expect(closedAfterSignal == true)
    }
  }
#endif
