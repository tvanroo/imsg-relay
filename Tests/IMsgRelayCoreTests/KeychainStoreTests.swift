import Foundation
import RelayCore
import Testing

@testable import IMsgRelayCore

private final class MockKeychainStoreBackend: KeychainBackend, @unchecked Sendable {
  private let lock = NSLock()
  private var storage: [String: Data] = [:]

  var updateCalls = 0
  var addCalls = 0
  var deleteCalls = 0
  var updateStatusOverride: Int32?
  var copyStatusOverride: Int32?

  func seed(account: String, data: Data) {
    lock.lock()
    defer { lock.unlock() }
    storage[account] = data
  }

  func storedData(account: String) -> Data? {
    lock.lock()
    defer { lock.unlock() }
    return storage[account]
  }

  func copyMatching(
    service: String,
    account: String,
    returnType: KeychainReturnType
  ) -> (status: Int32, data: Data?) {
    lock.lock()
    defer { lock.unlock() }
    if let override = copyStatusOverride {
      return (override, nil)
    }
    guard let data = storage[account] else {
      return (KeychainStatus.itemNotFound, nil)
    }
    return (KeychainStatus.success, returnType == .data ? data : nil)
  }

  func add(service: String, account: String, data: Data) -> Int32 {
    lock.lock()
    defer { lock.unlock() }
    addCalls += 1
    storage[account] = data
    return KeychainStatus.success
  }

  func update(service: String, account: String, data: Data) -> Int32 {
    lock.lock()
    defer { lock.unlock() }
    updateCalls += 1
    if let override = updateStatusOverride {
      return override
    }
    guard storage[account] != nil else {
      return KeychainStatus.itemNotFound
    }
    storage[account] = data
    return KeychainStatus.success
  }

  func delete(service: String, account: String) -> Int32 {
    lock.lock()
    defer { lock.unlock() }
    deleteCalls += 1
    return storage.removeValue(forKey: account) == nil
      ? KeychainStatus.itemNotFound : KeychainStatus.success
  }
}

@Suite("KeychainStore Tests")
struct KeychainStoreTests {
  @Test("saveSecret adds missing item, updates existing item in place, and never deletes")
  func saveAndUpdateInPlace() throws {
    let backend = MockKeychainStoreBackend()
    let store = KeychainStore(service: "com.imsg-relay.tests.oauth", backend: backend)

    try store.saveSecret(Data("token-v1".utf8), account: "oauth")
    #expect(backend.updateCalls == 1)
    #expect(backend.addCalls == 1)
    #expect(backend.deleteCalls == 0)
    #expect(try store.loadSecret(account: "oauth") == Data("token-v1".utf8))

    try store.saveSecret(Data("token-v2".utf8), account: "oauth")
    #expect(backend.updateCalls == 2)
    #expect(backend.addCalls == 1)
    #expect(backend.deleteCalls == 0)
    #expect(try store.loadSecret(account: "oauth") == Data("token-v2".utf8))
  }

  @Test(
    "saveSecret throws KeychainError.accessDenied and preserves existing item on ACL/lock errors",
    arguments: [
      KeychainStatus.interactionNotAllowed,
      KeychainStatus.authFailed,
      KeychainStatus.userCanceled,
    ]
  )
  func savePreservesSecretOnAccessDenied(status: Int32) throws {
    let backend = MockKeychainStoreBackend()
    let existing = Data("keep-me".utf8)
    backend.seed(account: "oauth", data: existing)
    backend.updateStatusOverride = status
    let store = KeychainStore(service: "com.imsg-relay.tests.oauth", backend: backend)

    #expect(throws: KeychainError.accessDenied(status)) {
      try store.saveSecret(Data("overwrite".utf8), account: "oauth")
    }

    #expect(backend.deleteCalls == 0)
    #expect(backend.addCalls == 0)
    #expect(backend.storedData(account: "oauth") == existing)
  }

  @Test("secretPresence distinguishes accessDenied from missing")
  func secretPresenceDistinguishesLocked() {
    let backend = MockKeychainStoreBackend()
    let store = KeychainStore(service: "com.imsg-relay.tests.oauth", backend: backend)

    #expect(store.secretPresence(account: "oauth") == .missing)
    backend.seed(account: "oauth", data: Data("ok".utf8))
    #expect(store.secretPresence(account: "oauth") == .present)

    backend.copyStatusOverride = KeychainStatus.interactionNotAllowed
    #expect(
      store.secretPresence(account: "oauth")
        == .accessDenied(KeychainStatus.interactionNotAllowed))
    #expect(store.hasSecret(account: "oauth") == false)
  }
}
