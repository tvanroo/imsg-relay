import IMsgRelayCore
import RelayCore
import Testing

struct GoogleDeliveryDirectoryTests {
  @Test func blockedContactLookupIsScopedToOneMailbox() {
    let handle = "somebody@example.test"
    let directory = InMemoryContactsDirectory(cards: [
      ResolvedContactCard(
        fullName: "Synthetic person", emails: [handle], phones: ["+14155550123"],
        rawHandle: handle, normalizedHandle: handle)
    ])
    let blocked = GoogleDestination()
    let active = GoogleDestination()
    var policy = CopyRoutePolicy()
    let route = CopyRoute(from: .contacts, to: .google(blocked.id.uuidString))
    policy.destinationRefusals.insert(route)
    let card = blocked.deliveryDirectory(directory, policy: policy).resolve(handle: handle)
    #expect(card.fullName == nil)
    #expect(card.phones.isEmpty)
    #expect(
      active.deliveryDirectory(directory, policy: policy).resolve(handle: handle).fullName
        == "Synthetic person")
    policy.destinationRefusals.remove(route)
    #expect(
      blocked.deliveryDirectory(directory, policy: policy).resolve(handle: handle).fullName
        == "Synthetic person")
    policy.readDisabled.insert(.contacts)
    #expect(
      active.deliveryDirectory(directory, policy: policy).resolve(handle: handle).fullName == nil)
  }
}
