import Foundation
import RelayCore

public protocol SecretStoring: Sendable {
  func saveSecret(_ value: Data, account: String) throws
  func loadSecret(account: String) throws -> Data?
  func deleteSecret(account: String) throws
}

public enum KeychainError: Error, LocalizedError, Sendable, Equatable {
  case accessDenied(Int32)
  case unhandledStatus(Int32)
  case unsupportedPlatform

  public var errorDescription: String? {
    switch self {
    case .accessDenied(let status):
      return "Keychain access denied or locked (OSStatus \(status))"
    case .unhandledStatus(let status):
      return "Keychain error (OSStatus \(status))"
    case .unsupportedPlatform:
      return "Keychain storage is only supported on macOS"
    }
  }
}

public struct KeychainStore: SecretStoring {
  public static let defaultService = "com.imsg-relay.google-oauth"

  private let store: KeychainGenericPasswordStore

  public var service: String { store.service }

  public init(
    service: String = KeychainStore.defaultService,
    backend: any KeychainBackend = SystemKeychainBackend()
  ) {
    self.store = KeychainGenericPasswordStore(service: service, backend: backend)
  }

  public func secretPresence(account: String) -> KeychainPresence {
    store.secretPresence(account: account)
  }

  public func hasSecret(account: String) -> Bool {
    store.hasSecret(account: account)
  }

  public func saveSecret(_ value: Data, account: String) throws {
    do {
      try store.saveSecret(value, account: account)
    } catch {
      throw mapError(error)
    }
  }

  public func replaceSecret(_ value: Data, account: String) throws {
    do {
      try store.replaceSecret(value, account: account)
    } catch {
      throw mapError(error)
    }
  }

  public func loadSecret(account: String) throws -> Data? {
    do {
      return try store.loadSecret(account: account)
    } catch {
      throw mapError(error)
    }
  }

  public func deleteSecret(account: String) throws {
    do {
      try store.deleteSecret(account: account)
    } catch {
      throw mapError(error)
    }
  }

  private func mapError(_ error: KeychainGenericPasswordStore.OperationError) -> KeychainError {
    switch error {
    case .accessDenied(let status):
      return .accessDenied(status)
    case .unhandledStatus(let status):
      return .unhandledStatus(status)
    case .unsupportedPlatform:
      return .unsupportedPlatform
    }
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
