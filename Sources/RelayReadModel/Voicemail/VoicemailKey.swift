#if os(macOS)
  import CryptoKit
  import Foundation
  import LocalAuthentication
  import RelayCore
  import Security

  public enum VoicemailKeyError: Error, Equatable, LocalizedError {
    case locked, denied, unavailable, missing, invalid, conflict, entitlement, deviceUnavailable

    public var errorDescription: String? {
      switch self {
      case .locked:
        "Unlock your Mac and login keychain, then retry voicemail."
      case .denied:
        "Keychain access was denied. Review access for Mac Relay in Keychain Access, then retry."
      case .unavailable:
        "The local keychain is unavailable. Sign in to your Mac and retry voicemail."
      case .missing:
        "The original voicemail key is missing. Use the Mac and login that created this history."
      case .invalid:
        "Mac Relay couldn’t open the voicemail key. Keep the existing history and contact support."
      case .conflict:
        "The voicemail key changed during setup. Quit other copies of Mac Relay and retry."
      case .deviceUnavailable:
        "This Mac needs a working Secure Enclave or a build with Data Protection Keychain access."
      case .entitlement:
        "This build can’t access device-only voicemail storage. Use a signed build with Keychain access."
      }
    }

    init(_ status: OSStatus) {
      switch status {
      case errSecInteractionNotAllowed, errSecInteractionRequired: self = .locked
      case errSecAuthFailed, errSecUserCanceled, errSecNoAccessForItem: self = .denied
      case errSecMissingEntitlement: self = .entitlement
      case errSecDecode: self = .invalid
      case errSecDuplicateItem: self = .conflict
      case errSecItemNotFound: self = .missing
      default: self = .unavailable
      }
    }
  }

  public enum VoicemailKey {
    enum Store { case protected, local }

    struct Backend {
      let read: (Store, String) throws -> Data?
      let insert: (Store, String, Data) throws -> Void
      let wrap: (String, SymmetricKey) throws -> Data
      let unwrap: (String, Data) throws -> SymmetricKey
      let supportsProtectedItems: () -> Bool
    }

    public static func deviceKey(purpose: String, allowCreation: Bool = true) throws -> SymmetricKey
    {
      try resolve(purpose: purpose, backend: .system) {
        guard allowCreation else { return false }
        guard purpose == "transcripts" else { return true }
        let file = RelayCorePaths.appSupportDirectory.appendingPathComponent(
          "Voicemail/voicemail-transcripts.sqlite")
        var info = stat()
        return lstat(file.path, &info) != 0 && errno == ENOENT
      }
    }

    /// Keep the original Data Protection identity authoritative. Neither a locked store nor a
    /// rejected access request means "missing". Never update or move an existing item.
    static func resolve(purpose: String, backend: Backend, canCreate: () -> Bool) throws
      -> SymmetricKey
    {
      var entitlementMissing = false
      do {
        if let data = try backend.read(.protected, purpose) {
          return try decoded(data)
        }
      } catch VoicemailKeyError.entitlement {
        entitlementMissing = true
      }
      if let data = try backend.read(.local, purpose) {
        return try backend.unwrap(purpose, data)
      }
      guard canCreate() else {
        throw entitlementMissing ? VoicemailKeyError.entitlement : VoicemailKeyError.missing
      }
      let key = SymmetricKey(size: .bits256)
      if !entitlementMissing && backend.supportsProtectedItems() {
        do {
          try backend.insert(.protected, purpose, key.withUnsafeBytes { Data($0) })
          return key
        } catch VoicemailKeyError.conflict {
          guard let data = try backend.read(.protected, purpose) else {
            throw VoicemailKeyError.conflict
          }
          return try decoded(data)
        } catch VoicemailKeyError.entitlement {
          // A read of a nonexistent item can succeed as "missing" even without a usable access group.
        }
      }
      let sealed = try backend.wrap(purpose, key)
      do {
        try backend.insert(.local, purpose, sealed)
      } catch VoicemailKeyError.conflict {
        guard let data = try backend.read(.local, purpose) else { throw VoicemailKeyError.conflict }
        return try backend.unwrap(purpose, data)
      }
      return key
    }

    static func decoded(_ data: Data) throws -> SymmetricKey {
      guard data.count == 32 else { throw VoicemailKeyError.invalid }
      return SymmetricKey(data: data)
    }

    static func query(_ store: Store, _ purpose: String, adding: Bool) -> [String: Any] {
      let context = LAContext()
      context.interactionNotAllowed = true
      let protected = store == .protected
      var query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: protected
          ? "com.mac-relay.voicemail" : "com.mac-relay.voicemail.enclave-v1",
        kSecAttrAccount as String: purpose,
        kSecAttrSynchronizable as String: false,
        kSecUseDataProtectionKeychain as String: protected,
        kSecUseAuthenticationContext as String: context,
      ]
      if !adding { query[kSecReturnData as String] = true }
      if adding && protected {
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
      }
      return query
    }
  }

  extension VoicemailKey.Backend {
    // The legacy macOS backend can try to auto-unlock the default keychain. Check it
    // before accessing any password data, without changing process-wide UI settings.
    private static func localQuery(_ store: VoicemailKey.Store, _ purpose: String, adding: Bool)
      throws -> [String: Any]
    {
      var query = VoicemailKey.query(store, purpose, adding: adding)
      if store == .local {
        var login: SecKeychain?
        let selected = SecKeychainCopyDefault(&login)
        guard selected == errSecSuccess, let login else { throw VoicemailKeyError.unavailable }
        var flags: SecKeychainStatus = 0
        let status = SecKeychainGetStatus(login, &flags)
        guard status == errSecSuccess else { throw VoicemailKeyError(status) }
        guard flags & UInt32(kSecUnlockStateStatus) != 0 else { throw VoicemailKeyError.locked }
        if adding {
          query[kSecUseKeychain as String] = login
        } else {
          query[kSecMatchSearchList as String] = [login]
        }
      }
      return query
    }

    static var system: Self {
      Self(
        read: { store, purpose in
          let query = try localQuery(store, purpose, adding: false)
          var result: CFTypeRef?
          let status = SecItemCopyMatching(query as CFDictionary, &result)
          if status == errSecItemNotFound { return nil }
          guard status == errSecSuccess else { throw VoicemailKeyError(status) }
          guard let data = result as? Data else { throw VoicemailKeyError.invalid }
          return data
        },
        insert: { store, purpose, data in
          var query = try localQuery(store, purpose, adding: true)
          query[kSecValueData as String] = data
          let status = SecItemAdd(query as CFDictionary, nil)
          guard status == errSecSuccess else { throw VoicemailKeyError(status) }
        },
        wrap: VoicemailDeviceEnvelope.wrap,
        unwrap: VoicemailDeviceEnvelope.unwrap,
        supportsProtectedItems: {
          guard let task = SecTaskCreateFromSelf(nil) else { return false }
          for name in [
            "com.apple.application-identifier", "application-identifier", "keychain-access-groups",
          ] {
            let value = SecTaskCopyValueForEntitlement(task, name as CFString, nil)
            if let group = value as? String, !group.isEmpty { return true }
            if let groups = value as? [String], !groups.isEmpty { return true }
          }
          return false
        })
    }
  }

  /// The file-based macOS keychain does not implement ThisDeviceOnly. It stores only a
  /// Secure Enclave representation and authenticated ciphertext, never a portable cache key.
  struct VoicemailDeviceEnvelope: Codable {
    let representation: Data
    let encapsulated: Data
    let ciphertext: Data

    static func seal(
      _ key: SymmetricKey, purpose: String, representation: Data,
      publicKey: P256.KeyAgreement.PublicKey
    ) throws -> Self {
      var sender = try HPKE.Sender(
        recipientKey: publicKey, ciphersuite: .P256_SHA256_AES_GCM_256,
        info: Data(purpose.utf8))
      let ciphertext = try sender.seal(
        key.withUnsafeBytes { Data($0) }, authenticating: representation)
      return Self(
        representation: representation, encapsulated: sender.encapsulatedKey, ciphertext: ciphertext
      )
    }

    func open<K: HPKEDiffieHellmanPrivateKey>(_ key: K, purpose: String) throws -> SymmetricKey {
      var recipient = try HPKE.Recipient(
        privateKey: key, ciphersuite: .P256_SHA256_AES_GCM_256,
        info: Data(purpose.utf8), encapsulatedKey: encapsulated)
      return try VoicemailKey.decoded(recipient.open(ciphertext, authenticating: representation))
    }

    static func wrap(_ purpose: String, _ key: SymmetricKey) throws -> Data {
      guard SecureEnclave.isAvailable else { throw VoicemailKeyError.deviceUnavailable }
      guard
        let access = SecAccessControlCreateWithFlags(
          nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, .privateKeyUsage, nil)
      else { throw VoicemailKeyError.unavailable }
      let context = LAContext()
      context.interactionNotAllowed = true
      do {
        let device = try SecureEnclave.P256.KeyAgreement.PrivateKey(
          accessControl: access, authenticationContext: context)
        let envelope = try seal(
          key, purpose: purpose, representation: device.dataRepresentation,
          publicKey: device.publicKey)
        let data = try JSONEncoder().encode(envelope)
        guard try unwrap(purpose, data) == key else { throw VoicemailKeyError.invalid }
        return data
      } catch let error as VoicemailKeyError { throw error } catch { throw classify(error) }
    }

    static func unwrap(_ purpose: String, _ data: Data) throws -> SymmetricKey {
      guard SecureEnclave.isAvailable else { throw VoicemailKeyError.deviceUnavailable }
      guard data.count <= 16384, let envelope = try? JSONDecoder().decode(Self.self, from: data)
      else {
        throw VoicemailKeyError.invalid
      }
      let context = LAContext()
      context.interactionNotAllowed = true
      do {
        let device = try SecureEnclave.P256.KeyAgreement.PrivateKey(
          dataRepresentation: envelope.representation, authenticationContext: context)
        return try envelope.open(device, purpose: purpose)
      } catch { throw classify(error) }
    }

    private static func classify(_ error: Error) -> VoicemailKeyError {
      let status = error as NSError
      if status.domain == NSOSStatusErrorDomain, let code = OSStatus(exactly: status.code) {
        return VoicemailKeyError(code)
      }
      if error is LAError { return .locked }
      return .invalid
    }
  }
#endif
