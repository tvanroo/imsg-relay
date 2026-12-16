import Foundation
import IMsgRelayCore

/// Keep sign-in changes in memory until all checks for this account have passed.
final class GoogleAccountEdits: SecretStoring, @unchecked Sendable {
  private let lock = NSLock()
  private let store: any SecretStoring
  private var staged: [String: Data?] = [:]

  init(_ store: any SecretStoring) { self.store = store }

  func loadSecret(account: String) throws -> Data? {
    try lock.withLock {
      if let value = staged[account] { return value }
      return try store.loadSecret(account: account)
    }
  }

  func saveSecret(_ value: Data, account: String) throws {
    lock.withLock { staged[account] = .some(value) }
  }

  func deleteSecret(account: String) throws {
    lock.withLock { staged[account] = .some(nil) }
  }

  private func apply(_ value: Data?, _ name: String) throws {
    if let value {
      try store.saveSecret(value, account: name)
    } else {
      try store.deleteSecret(account: name)
    }
  }

  func commit(_ persist: () throws -> Void) throws {
    try lock.withLock {
      var undo: [(String, Data?)] = []
      defer { staged.removeAll() }
      do {
        for (name, value) in staged {
          let previous = try store.loadSecret(account: name)
          guard previous != value else { continue }
          try apply(value, name)
          undo.append((name, previous))
        }
        try persist()
      } catch {
        var failed = false
        for (name, previous) in undo.reversed() {
          do { try apply(previous, name) } catch { failed = true }
        }
        if failed { throw RecoveryError.reconnect }
        throw error
      }
    }
  }

  enum RecoveryError: LocalizedError {
    case reconnect
    var errorDescription: String? {
      "Couldn’t restore the previous sign-in. Reconnect this account."
    }
  }
}

extension GoogleDestination {
  mutating func preserveActivation(from previous: GoogleDestination?) {
    isEnabled = previous?.isEnabled == true
    sendVoicemail = hasVoicemail
  }
}
