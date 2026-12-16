#if os(macOS)
  import CryptoKit
  import Foundation
  import LocalAuthentication
  import Security
  import XCTest

  @testable import RelayReadModel

  /// The tests never construct the system backend, ask for a credential, or use the Secure Enclave.
  private final class SyntheticVoicemailKeys {
    typealias Store = VoicemailKey.Store
    let device = P256.KeyAgreement.PrivateKey()
    var entitled = false
    var items = [Store: Data]()
    var reads = [Store]()
    var adds = [Store]()
    var rejectRead = [Store: VoicemailKeyError]()
    var rejectAdd = [Store: VoicemailKeyError]()
    var racingValue: Data?
    var wrappingFailure: VoicemailKeyError?
    var wraps = 0

    func resolve(_ purpose: String = "gmail-receipts", creating: Bool = true) throws -> SymmetricKey
    {
      let backend = VoicemailKey.Backend(
        read: { store, _ in
          self.reads.append(store)
          if let error = self.rejectRead[store] { throw error }
          return self.items[store]
        },
        insert: { store, _, data in
          self.adds.append(store)
          if let error = self.rejectAdd[store] {
            if error == .conflict { self.items[store] = self.racingValue }
            throw error
          }
          guard self.items[store] == nil else { throw VoicemailKeyError.conflict }
          self.items[store] = data
        },
        wrap: { purpose, key in
          self.wraps += 1
          if let error = self.wrappingFailure { throw error }
          let envelope = try VoicemailDeviceEnvelope.seal(
            key, purpose: purpose, representation: Data("synthetic".utf8),
            publicKey: self.device.publicKey)
          return try JSONEncoder().encode(envelope)
        },
        unwrap: { purpose, data in
          try JSONDecoder().decode(VoicemailDeviceEnvelope.self, from: data).open(
            self.device, purpose: purpose)
        },
        supportsProtectedItems: { self.entitled })
      return try VoicemailKey.resolve(purpose: purpose, backend: backend, canCreate: { creating })
    }
  }

  final class VoicemailKeyTests: XCTestCase {
    func testExistingProtectedKeyRemainsAuthoritative() throws {
      let backend = SyntheticVoicemailKeys()
      backend.items[.protected] = Data(repeating: 42, count: 32)
      backend.rejectRead[.local] = .denied
      let key = try backend.resolve(creating: false)
      XCTAssertTrue(key == SymmetricKey(data: Data(repeating: 42, count: 32)))
      XCTAssertEqual(backend.reads, [.protected])
      XCTAssertTrue(backend.adds.isEmpty)
    }

    func testDeveloperIDFallbackIsDeviceBoundAndStableAcrossUpgrades() throws {
      let backend = SyntheticVoicemailKeys()
      let original = try backend.resolve()
      XCTAssertEqual(backend.adds, [.local])
      let sealed = try XCTUnwrap(backend.items[.local])
      XCTAssertTrue(sealed.count > 32)
      backend.entitled = true
      let reopened = try backend.resolve(creating: false)
      XCTAssertTrue(original == reopened)
      XCTAssertEqual(backend.adds.count, 1)
      XCTAssertThrowsError(try backend.resolve("transcripts"))
      let other = SyntheticVoicemailKeys()
      other.items[.local] = sealed
      XCTAssertThrowsError(try other.resolve())
      XCTAssertTrue(other.adds.isEmpty)
    }

    func testMissingEntitlementOnReadOrAddAllowsOnlyDeviceBoundCreation() throws {
      for onRead in [false, true] {
        let backend = SyntheticVoicemailKeys()
        backend.entitled = true
        if onRead {
          backend.rejectRead[.protected] = .entitlement
        } else {
          backend.rejectAdd[.protected] = .entitlement
        }
        let created = try backend.resolve()
        XCTAssertEqual(backend.adds, onRead ? [.local] : [.protected, .local])
        XCTAssertNil(backend.items[.protected])
        XCTAssertTrue(created == (try backend.resolve(creating: false)))
        XCTAssertEqual(backend.wraps, 1)
      }
    }

    func testEntitledCleanInstallUsesOriginalProtection() throws {
      let backend = SyntheticVoicemailKeys()
      backend.entitled = true
      let original = try backend.resolve()
      XCTAssertTrue(original == (try backend.resolve()))
      XCTAssertEqual(backend.adds, [.protected])
      XCTAssertEqual(backend.wraps, 0)
    }

    func testExistingHistoryNeverGetsAReplacementKey() {
      for error in [nil, VoicemailKeyError.entitlement] {
        let backend = SyntheticVoicemailKeys()
        backend.rejectRead[.protected] = error
        XCTAssertThrowsError(try backend.resolve(creating: false)) {
          XCTAssertEqual($0 as? VoicemailKeyError, error ?? .missing)
        }
        XCTAssertTrue(backend.adds.isEmpty)
        XCTAssertEqual(backend.wraps, 0)
      }
    }

    func testDenialOrLockDoesNotFallThrough() {
      for error in [VoicemailKeyError.denied, .locked, .unavailable, .invalid] {
        for store in [VoicemailKey.Store.protected, .local] {
          let backend = SyntheticVoicemailKeys()
          backend.entitled = true
          backend.rejectRead[store] = error
          XCTAssertThrowsError(try backend.resolve()) {
            XCTAssertEqual($0 as? VoicemailKeyError, error)
          }
          XCTAssertEqual(backend.reads.last, store)
          XCTAssertTrue(backend.adds.isEmpty)
          XCTAssertEqual(backend.wraps, 0)
        }
        let backend = SyntheticVoicemailKeys()
        backend.entitled = true
        backend.rejectAdd[.protected] = error
        XCTAssertThrowsError(try backend.resolve()) {
          XCTAssertEqual($0 as? VoicemailKeyError, error)
        }
        XCTAssertEqual(backend.adds, [.protected])
        XCTAssertEqual(backend.wraps, 0)
      }
    }

    func testDamagedOrUnavailableKeyFailsClosed() throws {
      let backend = SyntheticVoicemailKeys()
      backend.items[.protected] = Data(repeating: 1, count: 31)
      XCTAssertThrowsError(try backend.resolve()) {
        XCTAssertEqual($0 as? VoicemailKeyError, .invalid)
      }
      backend.items.removeAll()
      backend.wrappingFailure = .deviceUnavailable
      XCTAssertThrowsError(try backend.resolve()) {
        XCTAssertEqual($0 as? VoicemailKeyError, .deviceUnavailable)
      }
      XCTAssertTrue(backend.adds.isEmpty)
      backend.items[.local] = Data("invalid".utf8)
      XCTAssertThrowsError(try backend.resolve())
      XCTAssertTrue(backend.adds.isEmpty)
    }

    func testDuplicateInsertUsesOnlyWinningKey() throws {
      for store in [VoicemailKey.Store.protected, .local] {
        let backend = SyntheticVoicemailKeys()
        backend.entitled = store == .protected
        let winner = try backend.resolve()
        backend.racingValue = backend.items.removeValue(forKey: store)
        backend.rejectAdd[store] = .conflict
        let result = try backend.resolve()
        XCTAssertTrue(winner == result)
        XCTAssertEqual(backend.reads.last, store)
        XCTAssertEqual(backend.adds, [store, store])
      }
    }

    func testErrorCategoriesDoNotExposeStatusOrCredentials() {
      for (code, expected) in [
        (errSecInteractionNotAllowed, VoicemailKeyError.locked), (errSecAuthFailed, .denied),
        (errSecUserCanceled, .denied), (errSecMissingEntitlement, .entitlement),
        (errSecNotAvailable, .unavailable), (errSecItemNotFound, .missing),
        (errSecDecode, .invalid), (errSecDuplicateItem, .conflict),
      ] {
        let error = VoicemailKeyError(code)
        XCTAssertEqual(error, expected)
        XCTAssertFalse(error.localizedDescription.contains(String(code)))
        XCTAssertFalse(error.localizedDescription.isEmpty)
      }
    }

    func testQueriesAreScopedNoninteractiveAndNeverSync() throws {
      for store in [VoicemailKey.Store.protected, .local] {
        for adding in [true, false] {
          let query = VoicemailKey.query(store, "transcripts", adding: adding)
          let context = try XCTUnwrap(query[kSecUseAuthenticationContext as String] as? LAContext)
          XCTAssertTrue(context.interactionNotAllowed)
          XCTAssertEqual(query[kSecAttrSynchronizable as String] as? Bool, false)
          XCTAssertEqual(
            query[kSecUseDataProtectionKeychain as String] as? Bool, store == .protected)
          XCTAssertEqual(query[kSecAttrAccount as String] as? String, "transcripts")
          XCTAssertEqual(query[kSecReturnData as String] as? Bool, adding ? nil : true)
          let protection = query[kSecAttrAccessible as String] as? String
          XCTAssertEqual(
            protection,
            adding && store == .protected
              ? kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String : nil)
        }
      }
    }
  }
#endif
