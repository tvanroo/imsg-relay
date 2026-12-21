import CryptoKit
import Foundation

/// Opaque account subjects are scoped to the authenticated household issuer.
/// A service can apply an owner's decision but never becomes the owner.
public struct ParentPolicy: Codable, Sendable, Equatable {
  public let issuer: String
  public let parent: String
  public let actor: String
  public let revision: UInt64
  public let managedDevice: String?
  public let validUntil: Date?

  public init(
    issuer: String, parent: String, actor: String, revision: UInt64,
    managedDevice: String? = nil, validUntil: Date? = nil
  ) {
    self.issuer = issuer
    self.parent = parent
    self.actor = actor
    self.revision = revision
    self.managedDevice = managedDevice
    self.validUntil = validUntil
  }
}

/// One local, fail-closed policy for each paired phone. Only public keys are persisted here.
public struct PhoneGrant: Codable, Sendable, Identifiable, Equatable {
  public let publicKey: String
  public var name: String
  public fileprivate(set) var parentPolicy: ParentPolicy?
  public var receiving = false
  public var intake: Set<String> = []
  public var shared: Set<String> = []
  public var previews = false
  public var role: String?
  public var retentionDays: [String: Int]?
  public var readers: [String: Set<String>]?

  public var id: String {
    Data(SHA256.hash(data: Data(publicKey.utf8))).base64EncodedString()
      .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  public init(publicKey: String, name: String) {
    self.publicKey = publicKey
    self.name = name
  }

  public func permits(_ source: String) -> Bool {
    intake.contains(source) && shared.contains(source)
  }
}

public struct PhoneRegistry: Sendable {
  public static let staging = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/Mac Relay Staging/Phones")
  public let root: URL
  public var file: URL { root.appendingPathComponent("devices.json") }

  public init(root: URL = Self.staging) { self.root = root }

  public func load(now: Date = Date()) throws -> [PhoneGrant] {
    guard FileManager.default.fileExists(atPath: file.path) else { return [] }
    let grants = try JSONDecoder().decode([PhoneGrant].self, from: Data(contentsOf: file))
    guard Set(grants.map(\.id)).count == grants.count, grants.count <= 12 else {
      throw CocoaError(.fileReadCorruptFile)
    }
    return grants.map { saved in
      guard let policy = saved.parentPolicy, policy.managedDevice != nil,
        (policy.validUntil ?? .distantPast) <= now
      else { return saved }
      var expired = saved
      expired.receiving = false
      expired.intake = []
      expired.shared = []
      expired.readers = nil
      expired.previews = false
      return expired
    }
  }

  public func update(_ phone: PhoneGrant) throws {
    try persist(phone, authorization: nil)
  }

  /// Trusted adapter boundary. The caller must authenticate the issuer and
  /// verify the actor's delegation for this exact phone and policy before use.
  /// Never populate this from an Android claim, QR code or bridge request.
  func applyParentPolicy(_ phone: PhoneGrant, verified policy: ParentPolicy) throws {
    try persist(phone, authorization: policy)
  }

  private func persist(_ proposed: PhoneGrant, authorization: ParentPolicy?) throws {
    var phone = proposed
    try FileManager.default.createDirectory(
      at: root, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    let fd = open(root.appendingPathComponent(".policy.lock").path, O_CREAT | O_RDWR, 0o600)
    guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
    defer { close(fd) }
    guard flock(fd, LOCK_EX) == 0 else { throw CocoaError(.fileWriteUnknown) }
    var grants = try load()
    let previous = grants.first { $0.id == phone.id }
    let current = previous?.parentPolicy
    if let policy = authorization {
      guard previous != nil, !policy.issuer.isEmpty, !policy.parent.isEmpty, !policy.actor.isEmpty,
        policy.revision > (current?.revision ?? 0),
        current == nil
          || (current?.issuer == policy.issuer && current?.parent == policy.parent
            && current?.managedDevice == policy.managedDevice),
        policy.managedDevice == nil || (policy.validUntil ?? .distantPast) > Date(),
        phone.shared.isSubset(of: phone.intake),
        !phone.previews || phone.shared.contains("android_photos")
      else { throw CocoaError(.fileWriteNoPermission) }
      if let device = policy.managedDevice {
        guard !device.isEmpty,
          !grants.contains(where: {
            $0.id != phone.id && $0.parentPolicy?.issuer == policy.issuer
              && $0.parentPolicy?.managedDevice == device
          })
        else { throw CocoaError(.fileWriteNoPermission) }
      }
      phone.parentPolicy = policy
    } else if current != nil || phone.parentPolicy != nil {
      throw CocoaError(.fileWriteNoPermission)
    }
    if phone.parentPolicy != nil { phone.readers = nil }
    phone.readers = phone.readers?.mapValues { $0.intersection(phone.intake) }.filter {
      !$0.value.isEmpty
    }
    if let i = grants.firstIndex(where: { $0.id == phone.id }) {
      grants[i] = phone
    } else {
      guard grants.count < 12 else { throw CocoaError(.fileWriteOutOfSpace) }
      grants.append(phone)
    }
    try JSONEncoder().encode(grants).write(to: file, options: .atomic)
  }
}
