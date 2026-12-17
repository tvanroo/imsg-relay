import Foundation
import RelayReadModel
import Testing

@testable import RelayMCP

@Suite("Assistant mailbox")
struct AssistantMailStoreTests {
  private let sender = MCPAssistantIdentity.local(token: "local-a")
  private let recipient = MCPAssistantIdentity.remote(deviceID: "one", grantID: "grant-b")
  private let other = MCPAssistantIdentity.remote(deviceID: "two", grantID: "grant-b")

  private var folder: URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString, isDirectory: true)
  }

  private var draft: AssistantMailRoute {
    AssistantMailRoute(
      sender: sender, senderName: "Review", recipient: recipient, recipientName: "Review")
  }

  @Test("Direction, credential and device matter even when display names match")
  func direction() async throws {
    let dir = folder
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try AssistantMailStore(directory: dir)
    #expect(try await store.routes().isEmpty)
    let route = try await store.enable(
      sender: sender, senderName: "Review", recipient: recipient, recipientName: "Review")
    #expect(try await store.outgoing(for: recipient).isEmpty)
    #expect(try await store.outgoing(for: sender) == [route])
    for wrong in [recipient, other] {
      await #expect(throws: AssistantMailError.denied) {
        try await store.send(
          from: wrong, routeID: route.id, requestID: UUID(), text: "Wrong direction")
      }
    }
    let id = try await store.send(
      from: sender, routeID: route.id, requestID: UUID(), text: "Review draft")
    let pending = try await store.inbox(for: recipient)
    #expect(pending.map(\.id) == [id])
    #expect(pending.first?.senderName == "Review")
    try await store.verifyInbox(for: recipient, messages: pending)
    for wrong in [sender, other] {
      #expect(try await store.inbox(for: wrong).isEmpty)
      await #expect(throws: AssistantMailError.denied) {
        try await store.acknowledge(for: wrong, messageID: id)
      }
      await #expect(throws: AssistantMailError.denied) {
        try await store.verifyInbox(for: wrong, messages: pending)
      }
    }
  }

  @Test("A retry after acknowledgement and restart never recreates a delivered message")
  func delivery() async throws {
    let dir = folder
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try AssistantMailStore(directory: dir)
    let routes = try await store.reconcile([draft])
    let route = try #require(routes.first)
    let request = UUID()
    let body = "Private synthetic note"
    let id = try await store.send(from: sender, routeID: route.id, requestID: request, text: body)
    let retry = try await store.send(
      from: sender, routeID: route.id, requestID: request, text: body)
    #expect(retry == id)
    await #expect(throws: AssistantMailError.conflict) {
      try await store.send(
        from: sender, routeID: route.id, requestID: request, text: "Another note")
    }
    let loaded = try AssistantMailStore(directory: dir, startsSuspended: true)
    await #expect(throws: AssistantMailError.denied) { try await loaded.inbox(for: recipient) }
    #expect(try await loaded.reconcile([draft]) == routes)
    let prior = try await loaded.inbox(for: recipient)
    #expect(prior.map(\.text) == [body])
    try await loaded.acknowledge(for: recipient, messageID: id)
    try await loaded.acknowledge(for: recipient, messageID: id)
    #expect(
      try await store.send(from: sender, routeID: route.id, requestID: request, text: body) == id)
    #expect(try await store.inbox(for: recipient).isEmpty)
    await #expect(throws: AssistantMailError.denied) {
      try await loaded.verifyInbox(for: recipient, messages: prior)
    }
    let url = dir.appendingPathComponent("mailbox.plist")
    let snapshot = try Data(contentsOf: url)
    #expect(snapshot.range(of: Data(body.utf8)) == nil)
    for (target, expected) in [(dir, 0o700), (url, 0o600)] {
      let attrs = try FileManager.default.attributesOfItem(atPath: target.path)
      #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == expected)
    }
  }

  @Test("Invalid reconciliation fails closed and disabling a flow fences every outstanding request")
  func revoke() async throws {
    let dir = folder
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try AssistantMailStore(directory: dir)
    let active = try await store.reconcile([draft])
    let route = try #require(active.first)
    let request = UUID()
    try await store.send(from: sender, routeID: route.id, requestID: request, text: "Before")
    let pending = try await store.inbox(for: recipient)
    await #expect(throws: AssistantMailError.conflict) {
      try await store.reconcile([draft, draft])
    }
    await #expect(throws: AssistantMailError.denied) { try await store.inbox(for: recipient) }
    try await store.reconcile([])
    let next = try await store.reconcile([route])
    #expect(next.first?.id != route.id)
    #expect(try await store.inbox(for: recipient).isEmpty)
    await #expect(throws: AssistantMailError.denied) {
      try await store.send(from: sender, routeID: route.id, requestID: request, text: "Before")
    }
    await #expect(throws: AssistantMailError.denied) {
      try await store.verifyInbox(for: recipient, messages: pending)
    }
    let fresh = try #require(next.first)
    try await store.send(from: sender, routeID: fresh.id, requestID: UUID(), text: "After")
    try await store.revoke(sender)
    #expect(try await store.inbox(for: recipient).isEmpty)
    #expect(try await store.routes().isEmpty)
  }

  @Test("Only the affected direction closes and pruning a disconnected recipient clears its queue")
  func independentDirections() async throws {
    let dir = folder
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try AssistantMailStore(directory: dir)
    let reverse = AssistantMailRoute(
      sender: recipient, senderName: "B", recipient: sender, recipientName: "A")
    let active = try await store.reconcile([draft, reverse])
    for route in active {
      try await store.send(from: route.sender, routeID: route.id, requestID: UUID(), text: "Check")
    }
    let route = try #require(active.first)
    try await store.disable(routeID: route.id)
    #expect(try await store.inbox(for: recipient).isEmpty)
    #expect(try await store.inbox(for: sender).count == 1)
    try await store.retainOnly([recipient])
    #expect(try await store.inbox(for: sender).isEmpty)
  }

  @Test("Message lifetime is bounded even across a restart")
  func expiry() async throws {
    let dir = folder
    defer { try? FileManager.default.removeItem(at: dir) }
    let now = Date()
    let store = try AssistantMailStore(directory: dir, clock: { now })
    let active = try await store.reconcile([draft])
    let route = try #require(active.first)
    try await store.send(from: sender, routeID: route.id, requestID: UUID(), text: "Expire")
    let pending = try await store.inbox(for: recipient)
    let item = try #require(pending.first)
    #expect(item.expiresAt.timeIntervalSince(item.createdAt) == 86_400)
    let after = try AssistantMailStore(directory: dir, clock: { now.addingTimeInterval(86_400) })
    #expect(try await after.inbox(for: recipient).isEmpty)
    await #expect(throws: AssistantMailError.denied) {
      try await after.verifyInbox(for: recipient, messages: pending)
    }
    #expect(try await store.inbox(for: recipient).isEmpty)
  }

  @Test("Input limits and commit-time permissions are enforced")
  func validation() async throws {
    let dir = folder
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try AssistantMailStore(directory: dir)
    await #expect(throws: AssistantMailError.invalidInput) {
      try await store.enable(sender: sender, senderName: "A", recipient: sender, recipientName: "A")
    }
    let active = try await store.reconcile([draft])
    let route = try #require(active.first)
    for invalid in ["", "\n   ", "x\0y", String(repeating: "é", count: 1025)] {
      await #expect(throws: AssistantMailError.invalidInput) {
        try await store.send(from: sender, routeID: route.id, requestID: UUID(), text: invalid)
      }
    }
    let gate = OneCheck()
    await #expect(throws: AssistantMailError.denied) {
      try await store.send(
        from: sender, routeID: route.id, requestID: UUID(), text: "Denied",
        authorize: { _ in gate.next() })
    }
    #expect(try await store.inbox(for: recipient).isEmpty)
    let id = try await store.send(
      from: sender, routeID: route.id, requestID: UUID(), text: "Allowed")
    let ackGate = OneCheck()
    await #expect(throws: AssistantMailError.denied) {
      try await store.acknowledge(for: recipient, messageID: id, authorize: { _ in ackGate.next() })
    }
    #expect(try await store.inbox(for: recipient).map(\.id) == [id])
  }

  @Test("A temporary pause preserves deliveries without granting either endpoint access")
  func pausedRoute() async throws {
    let dir = folder
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try AssistantMailStore(directory: dir)
    let alternate = AssistantMailRoute(
      sender: other, senderName: "Other", recipient: recipient, recipientName: "Review")
    let active = try await store.reconcile([draft, alternate])
    let first = try #require(active.first)
    let second = try #require(active.last)
    let id = try await store.send(from: sender, routeID: first.id, requestID: UUID(), text: "Hold")
    let pending = try await store.inbox(for: recipient)
    let offline = AssistantMailRoute(
      sender: sender, senderName: "Offline", recipient: recipient, recipientName: "Offline")
    try await store.reconcile([offline, alternate], paused: [sender])
    // Reopening must not launch a competing disk sweep during the next read.
    for _ in 0..<24 {
      let restarted = try AssistantMailStore(directory: dir)
      #expect(try await restarted.routes() == [second])
      #expect(try await store.outgoing(for: sender).isEmpty)
      #expect(try await store.inbox(for: recipient).isEmpty)
    }
    let next = try await store.send(
      from: other, routeID: second.id, requestID: UUID(), text: "Visible")
    #expect(try await store.inbox(for: recipient).map(\.id) == [next])
    for paused in [sender, recipient] {
      try await store.reconcile([draft, alternate], paused: [paused])
      await #expect(throws: AssistantMailError.denied) {
        try await store.verifyInbox(for: recipient, messages: pending)
      }
      await #expect(throws: AssistantMailError.denied) {
        try await store.acknowledge(for: recipient, messageID: id)
      }
      await #expect(throws: AssistantMailError.denied) {
        try await store.send(from: sender, routeID: first.id, requestID: UUID(), text: "Denied")
      }
    }
    #expect(try await store.reconcile([draft, alternate]) == active)
    #expect(try await store.inbox(for: recipient).map(\.id) == [id, next])
    try await store.reconcile([draft], paused: [sender])
    try await store.revoke(sender)
    try await store.reconcile([draft])
    #expect(try await store.inbox(for: recipient).isEmpty)
  }

  @Test("Concurrent retries enqueue once and a full inbox never evicts another message")
  func capacity() async throws {
    let dir = folder
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try AssistantMailStore(directory: dir)
    let active = try await store.reconcile([draft])
    let route = try #require(active.first)
    let request = UUID()
    let repeated = try await withThrowingTaskGroup(of: UUID.self) { group in
      for _ in 0..<20 {
        group.addTask {
          try await store.send(
            from: route.sender, routeID: route.id, requestID: request, text: "One")
        }
      }
      var ids: Set<UUID> = []
      for try await id in group { ids.insert(id) }
      return ids
    }
    #expect(repeated.count == 1)
    #expect(try await store.inbox(for: recipient).count == 1)
    for number in 2...100 {
      try await store.send(
        from: sender, routeID: route.id, requestID: UUID(), text: "Number \(number)")
    }
    await #expect(throws: AssistantMailError.full) {
      try await store.send(from: sender, routeID: route.id, requestID: UUID(), text: "Overflow")
    }
    let id = try await store.send(from: sender, routeID: route.id, requestID: request, text: "One")
    #expect(repeated == [id])
    let inbox = try await store.inbox(for: recipient)
    #expect(inbox.count == AssistantMailStore.maximumInbox)
    #expect(inbox.first?.id == id)
    #expect(inbox.last?.text == "Number 10")
    await #expect(throws: AssistantMailError.invalidInput) {
      try await store.inbox(for: recipient, limit: 11)
    }
  }

  @Test("An interrupted commit cannot leave a readable pending snapshot")
  func interruptedWriter() async throws {
    let dir = folder
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try AssistantMailStore(directory: dir)
    let active = try await store.reconcile([draft])
    let route = try #require(active.first)
    let cancelled = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await store.send(
        from: route.sender, routeID: route.id, requestID: UUID(), text: "Cancelled")
    }
    await #expect(throws: AssistantMailError.denied) { try await cancelled.value }
    let pending = dir.appendingPathComponent(".mailbox.next")
    try Data("interrupted".utf8).write(to: pending)
    let loaded = try AssistantMailStore(directory: dir)
    #expect(!FileManager.default.fileExists(atPath: pending.path))
    #expect(try await loaded.inbox(for: recipient).isEmpty)
    #expect(try await loaded.routes() == active)
  }

  @Test("Mailbox cannot follow a symlink to another file or silently reset a corrupt snapshot")
  func storage() async throws {
    let dir = folder
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try AssistantMailStore(directory: dir)
    let file = dir.appendingPathComponent("mailbox.plist")
    let other = dir.appendingPathComponent("other")
    let bytes = Data("synthetic".utf8)
    try bytes.write(to: other)
    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: other)
    await #expect(throws: AssistantMailError.unavailable) { try await store.reconcile([]) }
    #expect(try Data(contentsOf: other) == bytes)
    try FileManager.default.removeItem(at: file)
    try bytes.write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    #expect(throws: AssistantMailError.unavailable) { try AssistantMailStore(directory: dir) }
  }
}

private final class OneCheck: @unchecked Sendable {
  private let lock = NSLock()
  private var first = true
  func next() -> Bool {
    lock.withLock {
      defer { first = false }
      return first
    }
  }
}
