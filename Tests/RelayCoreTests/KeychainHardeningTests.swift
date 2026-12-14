import Foundation
import Testing

@testable import RelayCore

private final class MockKeychainBackend: KeychainBackend, @unchecked Sendable {
  struct Key: Hashable {
    let service: String
    let account: String
  }

  private let lock = NSLock()
  private var items: [Key: Data] = [:]

  var copyMatchingCalls: [(service: String, account: String, returnType: KeychainReturnType)] = []
  var addCalls: [(service: String, account: String, data: Data)] = []
  var updateCalls: [(service: String, account: String, data: Data)] = []
  var deleteCalls: [(service: String, account: String)] = []

  var copyMatchingStatusOverride: Int32?
  var addStatusOverride: Int32?
  var updateStatusOverride: Int32?
  var deleteStatusOverride: Int32?

  func seed(service: String, account: String, data: Data) {
    lock.lock()
    defer { lock.unlock() }
    items[Key(service: service, account: account)] = data
  }

  func storedData(service: String, account: String) -> Data? {
    lock.lock()
    defer { lock.unlock() }
    return items[Key(service: service, account: account)]
  }

  func copyMatching(
    service: String,
    account: String,
    returnType: KeychainReturnType
  ) -> (status: Int32, data: Data?) {
    lock.lock()
    defer { lock.unlock() }
    copyMatchingCalls.append((service: service, account: account, returnType: returnType))
    if let override = copyMatchingStatusOverride {
      return (override, nil)
    }
    guard let data = items[Key(service: service, account: account)] else {
      return (KeychainStatus.itemNotFound, nil)
    }
    return (KeychainStatus.success, returnType == .data ? data : nil)
  }

  func add(service: String, account: String, data: Data) -> Int32 {
    lock.lock()
    defer { lock.unlock() }
    addCalls.append((service: service, account: account, data: data))
    if let override = addStatusOverride {
      return override
    }
    let key = Key(service: service, account: account)
    if items[key] != nil {
      return -25299  // errSecDuplicateItem
    }
    items[key] = data
    return KeychainStatus.success
  }

  func update(service: String, account: String, data: Data) -> Int32 {
    lock.lock()
    defer { lock.unlock() }
    updateCalls.append((service: service, account: account, data: data))
    if let override = updateStatusOverride {
      return override
    }
    let key = Key(service: service, account: account)
    guard items[key] != nil else {
      return KeychainStatus.itemNotFound
    }
    items[key] = data
    return KeychainStatus.success
  }

  func delete(service: String, account: String) -> Int32 {
    lock.lock()
    defer { lock.unlock() }
    deleteCalls.append((service: service, account: account))
    if let override = deleteStatusOverride {
      return override
    }
    let key = Key(service: service, account: account)
    guard items.removeValue(forKey: key) != nil else {
      return KeychainStatus.itemNotFound
    }
    return KeychainStatus.success
  }
}

@Suite("Keychain Hardening Tests (A06)")
struct KeychainHardeningTests {
  private let service = "com.imsg-relay.tests.destinations"
  private let account = "s3-backup-account"

  @Test("Missing item updates with itemNotFound then calls add once and never delete")
  func saveMissingItemCallsAddOnceNeverDelete() throws {
    let backend = MockKeychainBackend()
    let store = DestinationSecretStore(service: service, backend: backend)
    let secret = Data("initial-secret".utf8)

    try store.saveSecret(secret, account: account)

    #expect(backend.updateCalls.count == 1)
    #expect(backend.addCalls.count == 1)
    #expect(backend.deleteCalls.isEmpty)
    #expect(backend.storedData(service: service, account: account) == secret)
    #expect(try store.loadSecret(account: account) == secret)
  }

  @Test("Existing item updates in place with zero add or delete calls")
  func saveExistingItemUpdatesInPlace() throws {
    let backend = MockKeychainBackend()
    let original = Data("original-secret".utf8)
    let updated = Data("rotated-secret".utf8)
    backend.seed(service: service, account: account, data: original)
    let store = DestinationSecretStore(service: service, backend: backend)

    try store.saveSecret(updated, account: account)

    #expect(backend.updateCalls.count == 1)
    #expect(backend.addCalls.isEmpty)
    #expect(backend.deleteCalls.isEmpty)
    #expect(backend.storedData(service: service, account: account) == updated)
  }

  @Test(
    "ACL or Keychain lock error during save throws without deleting or overwriting existing secret",
    arguments: [
      KeychainStatus.interactionNotAllowed,
      KeychainStatus.authFailed,
      KeychainStatus.userCanceled,
    ]
  )
  func saveNeverDeletesOnACLOrLockError(deniedStatus: Int32) throws {
    let backend = MockKeychainBackend()
    let existingSecret = Data("do-not-destroy".utf8)
    backend.seed(service: service, account: account, data: existingSecret)
    backend.updateStatusOverride = deniedStatus
    let store = DestinationSecretStore(service: service, backend: backend)

    #expect(throws: DestinationError.self) {
      try store.saveSecret(Data("new-secret".utf8), account: account)
    }

    #expect(backend.updateCalls.count == 1)
    #expect(backend.deleteCalls.isEmpty)
    #expect(backend.addCalls.isEmpty)
    #expect(backend.storedData(service: service, account: account) == existingSecret)
  }

  @Test("secretPresence distinguishes present, missing, and locked/accessDenied")
  func secretPresenceDistinguishesAccessDeniedFromMissing() {
    let backend = MockKeychainBackend()
    let store = DestinationSecretStore(service: service, backend: backend)

    #expect(store.secretPresence(account: account) == .missing)
    #expect(store.hasSecretResult(account: account) == .missing)
    #expect(store.hasSecret(account: account) == false)

    backend.seed(service: service, account: account, data: Data("present".utf8))
    #expect(store.secretPresence(account: account) == .present)
    #expect(store.hasSecret(account: account) == true)

    backend.copyMatchingStatusOverride = KeychainStatus.interactionNotAllowed
    #expect(
      store.secretPresence(account: account)
        == .accessDenied(KeychainStatus.interactionNotAllowed))
    #expect(store.hasSecret(account: account) == false)

    backend.copyMatchingStatusOverride = KeychainStatus.authFailed
    #expect(
      store.secretPresence(account: account) == .accessDenied(KeychainStatus.authFailed))
  }

  @Test("replaceSecret only deletes on explicit stale ACL authFailed, never on locked Keychain")
  func replaceSecretRespectsLockState() throws {
    let backend = MockKeychainBackend()
    let existing = Data("existing".utf8)
    backend.seed(service: service, account: account, data: existing)
    let store = DestinationSecretStore(service: service, backend: backend)

    // Locked Keychain must NOT delete on replaceSecret
    backend.updateStatusOverride = KeychainStatus.interactionNotAllowed
    #expect(throws: DestinationError.self) {
      try store.replaceSecret(Data("replacement".utf8), account: account)
    }
    #expect(backend.deleteCalls.isEmpty)
    #expect(backend.storedData(service: service, account: account) == existing)

    // Explicit stale-ACL recovery (-25293) clears and re-adds when update fails with authFailed
    backend.updateStatusOverride = KeychainStatus.authFailed
    try store.replaceSecret(Data("replacement".utf8), account: account)
    #expect(backend.deleteCalls.count == 1)
    #expect(backend.addCalls.count == 1)
    #expect(backend.storedData(service: service, account: account) == Data("replacement".utf8))
  }
}
