import Foundation

#if os(macOS)
  import Security
#endif

public protocol SecretStoring: Sendable {
  func saveSecret(_ value: Data, account: String) throws
  func loadSecret(account: String) throws -> Data?
  func deleteSecret(account: String) throws
}

public enum KeychainError: Error, LocalizedError, Sendable {
  case unhandledStatus(Int32)
  case unsupportedPlatform

  public var errorDescription: String? {
    switch self {
    case .unhandledStatus(let status):
      return "Keychain error (OSStatus \(status))"
    case .unsupportedPlatform:
      return "Keychain storage is only supported on macOS"
    }
  }
}

public struct KeychainStore: SecretStoring {
  public static let defaultService = "com.imsg-relay.google-oauth"

  public let service: String

  public init(service: String = KeychainStore.defaultService) {
    self.service = service
  }

  public func saveSecret(_ value: Data, account: String) throws {
    #if os(macOS)
      let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: account,
      ]
      let attributes: [String: Any] = [
        kSecValueData as String: value,
        kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
      ]
      let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
      if updateStatus == errSecSuccess {
        return
      }
      if updateStatus == errSecItemNotFound {
        var addQuery = query
        addQuery[kSecValueData as String] = value
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
          throw KeychainError.unhandledStatus(addStatus)
        }
        return
      }
      throw KeychainError.unhandledStatus(updateStatus)
    #else
      throw KeychainError.unsupportedPlatform
    #endif
  }

  public func loadSecret(account: String) throws -> Data? {
    #if os(macOS)
      let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: account,
        kSecReturnData as String: true,
        kSecMatchLimit as String: kSecMatchLimitOne,
      ]
      var item: CFTypeRef?
      let status = SecItemCopyMatching(query as CFDictionary, &item)
      if status == errSecItemNotFound {
        return nil
      }
      guard status == errSecSuccess else {
        throw KeychainError.unhandledStatus(status)
      }
      return item as? Data
    #else
      throw KeychainError.unsupportedPlatform
    #endif
  }

  public func deleteSecret(account: String) throws {
    #if os(macOS)
      let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: account,
      ]
      let status = SecItemDelete(query as CFDictionary)
      guard status == errSecSuccess || status == errSecItemNotFound else {
        throw KeychainError.unhandledStatus(status)
      }
    #else
      throw KeychainError.unsupportedPlatform
    #endif
  }
}

public final class InMemorySecretStore: SecretStoring, @unchecked Sendable {
  private let lock = NSLock()
  private var storage: [String: Data] = [:]

  public init() {}

  public func saveSecret(_ value: Data, account: String) throws {
    lock.lock()
    defer { lock.unlock() }
    storage[account] = value
  }

  public func loadSecret(account: String) throws -> Data? {
    lock.lock()
    defer { lock.unlock() }
    return storage[account]
  }

  public func deleteSecret(account: String) throws {
    lock.lock()
    defer { lock.unlock() }
    storage.removeValue(forKey: account)
  }
}
