import Foundation

#if os(macOS)
  import Security
#endif

/// Common Security framework `OSStatus` constants for generic password Keychain operations.
public enum KeychainStatus {
  public static let success: Int32 = 0
  public static let unimplemented: Int32 = -4
  public static let userCanceled: Int32 = -128
  public static let authFailed: Int32 = -25293
  public static let itemNotFound: Int32 = -25300
  public static let interactionNotAllowed: Int32 = -25308

  public static func isAccessDenied(_ status: Int32) -> Bool {
    status == interactionNotAllowed || status == authFailed || status == userCanceled
  }
}

/// Tri-state presence check so locked/denied Keychain access is never conflated with missing items.
public enum KeychainPresence: Sendable, Equatable {
  case present
  case missing
  case accessDenied(Int32)
}

/// Selects whether `SecItemCopyMatching` should inspect attributes or return secret bytes.
public enum KeychainReturnType: Sendable, Equatable {
  case data
  case attributes
}

/// Abstraction over OS-level Keychain generic password operations for deterministic unit testing.
public protocol KeychainBackend: Sendable {
  var isAvailable: Bool { get }
  func copyMatching(
    service: String,
    account: String,
    returnType: KeychainReturnType
  ) -> (status: Int32, data: Data?)
  func add(service: String, account: String, data: Data) -> Int32
  func update(service: String, account: String, data: Data) -> Int32
  func delete(service: String, account: String) -> Int32
}

extension KeychainBackend {
  public var isAvailable: Bool { true }
}

/// Production `KeychainBackend` backed by macOS Security framework `SecItem*` APIs.
public struct SystemKeychainBackend: KeychainBackend {
  public init() {}

  public var isAvailable: Bool {
    #if os(macOS)
      return true
    #else
      return false
    #endif
  }

  public func copyMatching(
    service: String,
    account: String,
    returnType: KeychainReturnType
  ) -> (status: Int32, data: Data?) {
    #if os(macOS)
      var query = baseQuery(service: service, account: account)
      query[kSecMatchLimit as String] = kSecMatchLimitOne
      switch returnType {
      case .data:
        query[kSecReturnData as String] = true
      case .attributes:
        query[kSecReturnAttributes as String] = true
      }
      var item: CFTypeRef?
      let status = SecItemCopyMatching(query as CFDictionary, &item)
      guard status == errSecSuccess else {
        return (status, nil)
      }
      return (status, returnType == .data ? (item as? Data) : nil)
    #else
      return (KeychainStatus.unimplemented, nil)
    #endif
  }

  public func add(service: String, account: String, data: Data) -> Int32 {
    #if os(macOS)
      var query = baseQuery(service: service, account: account)
      query[kSecValueData as String] = data
      query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
      return SecItemAdd(query as CFDictionary, nil)
    #else
      return KeychainStatus.unimplemented
    #endif
  }

  public func update(service: String, account: String, data: Data) -> Int32 {
    #if os(macOS)
      let query = baseQuery(service: service, account: account)
      let attrs: [String: Any] = [
        kSecValueData as String: data,
        kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
      ]
      return SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
    #else
      return KeychainStatus.unimplemented
    #endif
  }

  public func delete(service: String, account: String) -> Int32 {
    #if os(macOS)
      let query = baseQuery(service: service, account: account)
      return SecItemDelete(query as CFDictionary)
    #else
      return KeychainStatus.unimplemented
    #endif
  }

  #if os(macOS)
    private func baseQuery(service: String, account: String) -> [String: Any] {
      [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: account,
      ]
    }
  #endif
}

/// Shared non-destructive Keychain generic-password operations used by `DestinationSecretStore`
/// and `KeychainStore`. Never deletes an existing secret on update ACL/lock failures.
public struct KeychainGenericPasswordStore: Sendable {
  public enum OperationError: Error, Sendable, Equatable {
    case accessDenied(Int32)
    case unhandledStatus(Int32)
    case unsupportedPlatform
  }

  public let service: String
  public let backend: any KeychainBackend

  public init(service: String, backend: any KeychainBackend = SystemKeychainBackend()) {
    self.service = service
    self.backend = backend
  }

  public func secretPresence(account: String) -> KeychainPresence {
    guard backend.isAvailable else {
      return .missing
    }
    let (status, _) = backend.copyMatching(
      service: service, account: account, returnType: .attributes)
    if status == KeychainStatus.success {
      return .present
    }
    if status == KeychainStatus.itemNotFound {
      return .missing
    }
    return .accessDenied(status)
  }

  public func hasSecret(account: String) -> Bool {
    secretPresence(account: account) == .present
  }

  public func deleteSecret(account: String) throws(OperationError) {
    guard backend.isAvailable else {
      throw .unsupportedPlatform
    }
    let status = backend.delete(service: service, account: account)
    guard status == KeychainStatus.success || status == KeychainStatus.itemNotFound else {
      throw mapStatusError(status)
    }
  }

  /// Updates an existing secret in place, adding only when `errSecItemNotFound` is returned.
  /// Never deletes existing items when update fails due to lock or ACL denial.
  public func saveSecret(_ data: Data, account: String) throws(OperationError) {
    guard backend.isAvailable else {
      throw .unsupportedPlatform
    }
    let updateStatus = backend.update(service: service, account: account, data: data)
    if updateStatus == KeychainStatus.success {
      return
    }
    if updateStatus == KeychainStatus.itemNotFound {
      let addStatus = backend.add(service: service, account: account, data: data)
      guard addStatus == KeychainStatus.success else {
        throw mapStatusError(addStatus)
      }
      return
    }
    throw mapStatusError(updateStatus)
  }

  /// Explicit caller-initiated replacement for manual recovery of stale-ACL items (`errSecAuthFailed`).
  /// Still refuses to delete if the Keychain is locked (`errSecInteractionNotAllowed`) or canceled.
  public func replaceSecret(_ data: Data, account: String) throws(OperationError) {
    do {
      try saveSecret(data, account: account)
    } catch .accessDenied(let status) where status == KeychainStatus.authFailed {
      try deleteSecret(account: account)
      let addStatus = backend.add(service: service, account: account, data: data)
      guard addStatus == KeychainStatus.success else {
        throw mapStatusError(addStatus)
      }
    }
  }

  public func loadSecret(account: String) throws(OperationError) -> Data? {
    guard backend.isAvailable else {
      throw .unsupportedPlatform
    }
    let (status, data) = backend.copyMatching(
      service: service, account: account, returnType: .data)
    if status == KeychainStatus.itemNotFound {
      return nil
    }
    guard status == KeychainStatus.success else {
      throw mapStatusError(status)
    }
    return data
  }

  private func mapStatusError(_ status: Int32) -> OperationError {
    KeychainStatus.isAccessDenied(status) ? .accessDenied(status) : .unhandledStatus(status)
  }
}

/// Generic Keychain helper scoped to `com.mac-relay.destinations` so destination secrets
/// (S3 keys, Restic passwords) stay out of `config.json`, CLI args, and logs.
public struct DestinationSecretStore: Sendable {
  private let store: KeychainGenericPasswordStore

  public var service: String { store.service }

  public init(
    service: String = RelayCorePaths.destinationsKeychainService,
    backend: any KeychainBackend = SystemKeychainBackend()
  ) {
    self.store = KeychainGenericPasswordStore(service: service, backend: backend)
  }

  public func secretPresence(account: String) -> KeychainPresence {
    store.secretPresence(account: account)
  }

  public func hasSecretResult(account: String) -> KeychainPresence {
    store.secretPresence(account: account)
  }

  public func hasSecret(account: String) -> Bool {
    store.hasSecret(account: account)
  }

  public func deleteSecret(account: String) throws {
    do {
      try store.deleteSecret(account: account)
    } catch .unsupportedPlatform {
      return
    } catch {
      throw destinationError(for: error, action: "delete")
    }
  }

  public func saveSecret(_ data: Data, account: String) throws {
    do {
      try store.saveSecret(data, account: account)
    } catch {
      throw destinationError(for: error, action: "save")
    }
  }

  public func replaceSecret(_ data: Data, account: String) throws {
    do {
      try store.replaceSecret(data, account: account)
    } catch {
      throw destinationError(for: error, action: "replace")
    }
  }

  public func loadSecret(account: String) throws -> Data? {
    do {
      return try store.loadSecret(account: account)
    } catch .unsupportedPlatform {
      return nil
    } catch {
      throw destinationError(for: error, action: "load")
    }
  }

  private func destinationError(
    for error: KeychainGenericPasswordStore.OperationError,
    action: String
  ) -> DestinationError {
    switch error {
    case .accessDenied(let status):
      return .invalidConfiguration(
        "Keychain \(action) access denied or locked (OSStatus \(status))")
    case .unhandledStatus(let status):
      return .invalidConfiguration("Keychain \(action) failed (OSStatus \(status))")
    case .unsupportedPlatform:
      return .invalidConfiguration("Keychain not supported on this platform")
    }
  }
}
