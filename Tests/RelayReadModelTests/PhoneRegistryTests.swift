import Foundation
import Testing

@testable import RelayReadModel

struct PhoneRegistryTests {
  @Test func delegatedPolicyKeepsParentOwnership() throws {
    let registry = PhoneRegistry(
      root: FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString))
    var phone = PhoneGrant(publicKey: "one", name: "One")
    try registry.update(phone)
    func policy(_ revision: UInt64, parent: String = "parent", actor: String = "service")
      -> ParentPolicy
    {
      ParentPolicy(issuer: "household", parent: parent, actor: actor, revision: revision)
    }
    try registry.applyParentPolicy(phone, verified: policy(1, actor: "parent"))
    phone.intake = ["android_activity"]
    try registry.applyParentPolicy(phone, verified: policy(2))
    #expect(try registry.load().first?.parentPolicy == policy(2))
    #expect(throws: CocoaError.self) { try registry.update(phone) }
    #expect(throws: CocoaError.self) { try registry.applyParentPolicy(phone, verified: policy(1)) }
    #expect(throws: CocoaError.self) {
      try registry.applyParentPolicy(phone, verified: policy(3, parent: "service"))
    }
    #expect(try registry.load().first?.parentPolicy == policy(2))
  }

  @Test func managedDeviceScopeAndExpiry() throws {
    let registry = PhoneRegistry(
      root: FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString))
    var first = PhoneGrant(publicKey: "one", name: "One")
    let second = PhoneGrant(publicKey: "two", name: "Two")
    try registry.update(first)
    try registry.update(second)
    let end = Date().addingTimeInterval(120)
    let policy = ParentPolicy(
      issuer: "home", parent: "parent", actor: "parent", revision: 1,
      managedDevice: "device", validUntil: end)
    first.receiving = true
    first.intake = ["android_activity"]
    first.shared = first.intake
    try registry.applyParentPolicy(first, verified: policy)
    #expect(try registry.load()[0].receiving)
    #expect(throws: CocoaError.self) { try registry.applyParentPolicy(second, verified: policy) }
    let expired = try registry.load(now: end.addingTimeInterval(1))[0]
    #expect(!expired.receiving && expired.shared.isEmpty && expired.intake.isEmpty)
    #expect(expired.parentPolicy != nil)
    #expect(throws: CocoaError.self) { try registry.update(expired) }
  }
}
