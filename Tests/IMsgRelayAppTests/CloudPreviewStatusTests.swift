import RelayReadModel
import Testing

@testable import IMsgRelayApp

struct CloudPreviewStatusTests {
  @Test func scopeAndMacLimitAreIndependent() {
    let noScope = CloudPreviewStatus(approved: false, allowedOnMac: true)
    let blocked = CloudPreviewStatus(approved: true, allowedOnMac: false)
    let sources: Set<MCPSource> = [.photos, .immich, .contacts]
    #expect(noScope.libraries(in: sources).isEmpty)
    #expect(blocked.libraries(in: sources).isEmpty)
    #expect(noScope.summary(for: sources).contains("off for this connection"))
    #expect(blocked.summary(for: sources).contains("off in Cloud permissions"))
    #expect(noScope.hint(for: .photos, enabled: true) == noScope.summary(for: sources))
  }

  @Test func summaryUsesOnlyReadableLibrariesAndShowsPreviewRestoration() {
    let previews = CloudPreviewStatus(approved: true, allowedOnMac: true)
    #expect(previews.libraries(in: [.photos, .contacts, .immich]) == [.photos, .immich])
    #expect(previews.summary(for: [.messages]).contains("previews are off"))
    #expect(previews.summary(for: [.photos]).contains("on for Photos"))
    #expect(!previews.summary(for: [.photos]).contains("Immich"))
    #expect(previews.hint(for: .messages, enabled: true) == nil)
    #expect(previews.hint(for: .immich, enabled: false)?.contains("also allows") == true)
    #expect(previews.hint(for: .photos, enabled: true)?.contains("location") == true)
  }
}
