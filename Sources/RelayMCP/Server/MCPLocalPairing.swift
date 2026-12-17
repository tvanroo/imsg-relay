import CryptoKit
import Foundation
import RelayReadModel

/// Only the app's private stdio proxy receives this coordinator. A code is
/// useful only alongside the selected launcher's independent credential.
/// Serialize issuance, invalidation and redemption with the editor on the Mac.
@MainActor
public final class MCPLocalPairing {
  public struct Ticket: Sendable, CustomStringConvertible {
    public let code: String
    public let expires: Date
    public var description: String { "Local setup (redacted)" }
  }

  private struct Pending {
    let identity: MCPAssistantIdentity
    let digest: SHA256.Digest
    let expires: Date
    let deadline: ContinuousClock.Instant
    let confirm: @MainActor () -> Bool
  }

  private var pending: [HarnessID: Pending] = [:]
  private let clock: () -> Date

  public init() { self.clock = Date.init }
  init(clock: @escaping () -> Date) { self.clock = clock }

  public func issue(
    for harness: HarnessID, identity: MCPAssistantIdentity,
    confirm: @escaping @MainActor () -> Bool
  ) -> Ticket? {
    guard !identity.isRemote else { return nil }
    let code = UUID().uuidString.lowercased()
    let expires = clock().addingTimeInterval(600)
    pending = pending.filter { $0.value.identity != identity }
    pending[harness] = Pending(
      identity: identity, digest: SHA256.hash(data: Data(code.utf8)), expires: expires,
      deadline: .now.advanced(by: .seconds(600)), confirm: confirm)
    return Ticket(code: code, expires: expires)
  }

  public func cancel(_ harness: HarnessID) { pending[harness] = nil }

  private func match(_ caller: MCPCallerKind) -> (key: HarnessID, value: Pending)? {
    guard !caller.isRemote, let identity = caller.individualAssistantIdentity else { return nil }
    let now = clock()
    pending = pending.filter { $0.value.expires > now && $0.value.deadline > .now }
    return pending.first { $0.value.identity == identity }
  }

  func available(for caller: MCPCallerKind) -> Bool { match(caller) != nil }

  func redeem(_ code: String, caller: MCPCallerKind) -> Bool {
    guard !Task.isCancelled, code.utf8.count == 36, let (harness, candidate) = match(caller),
      SHA256.hash(data: Data(code.utf8)) == candidate.digest
    else { return false }
    // Remove before the synchronous confirmation callback, including on failure.
    pending[harness] = nil
    return candidate.confirm()
  }
}

extension MCPServer {
  static let setupToolName = "local_pair"
  static let setupTool: MCPJSONValue = .object([
    "name": .string(setupToolName),
    "description": .string(
      "Confirm the Mac Relay launcher with the one-time code in the user's setup prompt. "
        + "Use it once. Never echo or store it. This grants no additional data access."),
    "inputSchema": .object([
      "type": .string("object"), "additionalProperties": .bool(false),
      "required": .array([.string("code")]),
      "properties": .object([
        "code": .object(["type": .string("string"), "minLength": .int(36), "maxLength": .int(36)])
      ]),
    ]),
    "annotations": .object([
      "readOnlyHint": .bool(false), "destructiveHint": .bool(false),
      "idempotentHint": .bool(false), "openWorldHint": .bool(false),
    ]),
  ])

  func pairLocal(
    id: MCPJSONValue, args: MCPJSONValue?, caller: MCPCallerKind, version: MCPProtocolVersion
  ) async -> MCPJSONValue {
    guard let localPairing, args?.objectValue?.count == 1,
      let code = args?["code"]?.stringValue, code.utf8.count == 36,
      await localPairing.redeem(code, caller: caller)
    else { return makeErrorEnvelope(id: id, code: -32602, message: "Invalid setup request") }
    // No source data or identity leaves the Mac in the setup receipt.
    var result: [String: MCPJSONValue] = [
      "content": .array([
        .object([
          "type": .string("text"),
          "text": .string(
            "Connected. Use sources_list to check the access available to this assistant."),
        ])
      ])
    ]
    if version == .v20260728 { result["resultType"] = .string("complete") }
    return makeResultEnvelope(id: id, result: .object(result))
  }
}
