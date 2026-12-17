import Foundation
import IMsgRelayCore

extension LiveReadModelService {
  // Register only records that survived filtering, pagination and response size limits.
  // Calls without a transport (e.g. a direct service read) verify immediately.
  func checkOutgoing(
    _ records: [NormalizedSourceRecord], source: MCPSource, caller: MCPCallerKind,
    policy: MCPPolicySnapshot
  ) async throws {
    guard !records.isEmpty else { return }
    let validate: @Sendable () async throws -> Void
    switch source {
    case .photos:
      try await (photos as? PhotosSourceAdapter)?.requireCurrent(records)
      return
    case .notes:
      guard let live = notes as? NotesSourceAdapter else { return }
      validate = { try await live.verify(records) }
    case .voiceMemos:
      guard let live = voiceMemos as? VoiceMemosSourceAdapter else { return }
      validate = { try await live.verify(records) }
    case .contacts:
      guard let live = contacts as? ContactsSourceAdapter else { return }
      validate = { try await live.verify(records) }
    case .messages:
      guard let live = messages as? MessagesSourceAdapter else { return }
      validate = { [tccChecker] in
        try await AssistantMessageDirectory.withAccess(
          policy: policy, caller: caller, checker: tccChecker
        ) {
          try await live.verify(records)
        }
      }
    default:
      // Immich and expanded readers register their own checks.
      return
    }

    let verify: @Sendable () async throws -> Void = { [self] in
      try Task.checkCancellation()
      try await reverifyAccess(
        source: source, caller: caller, expectedPolicy: policy, requirePreview: false)
      try await validate()
      try await reverifyAccess(
        source: source, caller: caller, expectedPolicy: policy, requirePreview: false)
    }
    if let checks = MCPReadBudget.checks {
      checks.requireInput(verify)
    } else {
      try await verify()
    }
  }
}

// Name resolution is local to a single authorized read. Return checks start
// with a fresh directory so a renamed or removed contact cannot survive a queue.
struct AssistantMessageDirectory: ContactDirectoryProviding {
  private final class Names: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]

    func name(_ handle: String, resolver: CallHistoryContacts) -> String? {
      guard resolver.authorized(), !Task.isCancelled,
        MCPReadBudget.deadline.map({ ContinuousClock.now < $0 }) ?? true
      else { return nil }
      if let cached = lock.withLock({ values[handle] }) { return cached.nilIfEmpty }
      let result = resolver.name(handle).flatMap { ImmichAssetPrivacy.text($0) }
      guard resolver.authorized() else { return nil }
      lock.withLock {
        if values.count < 512 { values[handle] = result ?? "" }
      }
      return result
    }
  }

  @TaskLocal private static var names: Names?
  let resolver: CallHistoryContacts
  init(resolver: CallHistoryContacts = .live) { self.resolver = resolver }

  static func withAccess<Result: Sendable>(
    policy: MCPPolicySnapshot, caller: MCPCallerKind, checker: any TCCAuthorizationChecking,
    read: () async throws -> Result
  ) async throws -> Result {
    try await MessageProjectionHelper.withContactsAccess(
      policy: policy, caller: caller, checker: checker
    ) {
      let cache = MessageProjectionHelper.canResolveNames ? Names() : nil
      return try await $names.withValue(cache) { try await read() }
    }
  }

  func resolve(handle: String) -> ResolvedContactCard {
    let name = handle.utf8.count <= 320 ? Self.names?.name(handle, resolver: resolver) : nil
    return ResolvedContactCard(fullName: name, rawHandle: handle, normalizedHandle: handle)
  }

  func reload() {}
}
