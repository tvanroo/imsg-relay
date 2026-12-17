#if os(macOS)
  import Foundation
  import Testing

  @testable import RelayReadModel

  @Suite("Bounded folder traversal without Spotlight")
  struct FoldersWalkTests {
    private func withTree(_ body: (URL) throws -> Void) throws {
      let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(
        at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      defer { try? FileManager.default.removeItem(at: root) }
      try body(root)
    }

    private func open(_ url: URL) throws -> FoldersAccess.Entry {
      try #require(FoldersAccess.Entry(parent: nil, url: url))
    }

    private func request() -> MCPScopedReadRequest {
      MCPScopedReadRequest(
        source: .folders, selection: MCPResourceSelection(resourceIDs: ["fixture"]),
        deadline: .now.advanced(by: .seconds(5)))
    }

    @Test func resumptionAcrossBuffersAndNestedDirectories() throws {
      try withTree { root in
        let folder = root.appendingPathComponent("Nested")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        var expected = Set<String>(["Nested"])
        for i in 0..<525 {
          let name = String(repeating: "x", count: 180) + "-\(i).md"
          expected.insert("Nested/" + name)
          try Data().write(to: folder.appendingPathComponent(name))
        }
        var walk = FoldersWalk()
        var found = Set<String>()
        var counts = [Int]()
        for _ in 0..<5 {
          var count = 0
          let done = try walk.collect(root: open(root), request: request()) { path, entry in
            #expect(entry != nil)
            #expect(found.insert(path.joined(separator: "/")).inserted)
            count += 1
            return true
          }
          counts.append(count)
          if done { break }
          walk = try JSONDecoder().decode(FoldersWalk.self, from: JSONEncoder().encode(walk))
        }
        #expect(counts == [250, 250, 26])
        #expect(found == expected)
        #expect(walk.stack.isEmpty)
      }
    }

    @Test func pauseOnEveryDirectoryAndFile() throws {
      try withTree { root in
        var expected = Set<String>()
        for folder in ["First", "Second", "Empty"] {
          let directory = root.appendingPathComponent(folder)
          try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
          expected.insert(folder)
          if folder == "Empty" { continue }
          try Data().write(to: directory.appendingPathComponent("Child.md"))
          expected.insert(folder + "/Child.md")
        }
        var walk = FoldersWalk()
        for _ in 0...expected.count {
          let done = try walk.collect(root: open(root), request: request()) { path, _ in
            #expect(expected.remove(path.joined(separator: "/")) != nil)
            return false
          }
          if done { break }
          walk = try JSONDecoder().decode(FoldersWalk.self, from: JSONEncoder().encode(walk))
        }
        #expect(expected.isEmpty)
        #expect(walk.stack.isEmpty)
      }
    }

    @Test func staleIntermediateDirectoryStopsBeforeNextVisit() throws {
      try withTree { root in
        let parent = root.appendingPathComponent("Parent")
        let nested = parent.appendingPathComponent("Nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data().write(to: nested.appendingPathComponent("Child.md"))
        var walk = FoldersWalk()
        let done = try walk.collect(root: open(root), request: request()) { path, _ in
          path.count < 2
        }
        #expect(!done)
        #expect(walk.stack.count == 3)
        try Data().write(to: parent.appendingPathComponent("Changed.md"))
        #expect(throws: MCPErrorPayload.cursorInvalid()) {
          _ = try walk.collect(root: open(root), request: request()) { _, _ in
            Issue.record("Resumed through a changed parent")
            return false
          }
        }
      }
    }

    @Test func mutationAtPageBoundaryRejectsPage() throws {
      try withTree { root in
        let folder = root.appendingPathComponent("Nested")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data().write(to: folder.appendingPathComponent("Child.md"))
        var walk = FoldersWalk()
        #expect(throws: MCPErrorPayload.cursorInvalid()) {
          _ = try walk.collect(root: open(root), request: request()) { path, _ in
            guard path.count == 2 else { return true }
            try Data().write(to: folder.appendingPathComponent("Changed.md"))
            return false
          }
        }
      }
    }

    @Test func invalidAndOversizedReplayRejected() throws {
      try withTree { root in
        let entry = try open(root)
        for count in [1, 10001, Int.max] {
          var walk = FoldersWalk()
          walk.stack = [.init(component: "", stamp: entry.stamp, consumed: count)]
          #expect(throws: MCPErrorPayload.cursorInvalid()) {
            _ = try walk.collect(root: entry, request: request()) { _, _ in
              Issue.record("Invalid replay should fail before visiting")
              return true
            }
          }
        }
      }
    }

    @Test func cancellationAtPageBoundaryAbortsTraversal() async {
      let task = Task {
        try withTree { root in
          try Data().write(to: root.appendingPathComponent("First.md"))
          var walk = FoldersWalk()
          _ = try walk.collect(root: open(root), request: request()) { _, _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return false
          }
        }
      }
      await #expect(throws: CancellationError.self) { try await task.value }
    }
  }
#endif
