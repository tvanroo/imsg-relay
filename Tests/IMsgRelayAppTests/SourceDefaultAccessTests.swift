import RelayReadModel
import Testing

@testable import IMsgRelayApp

struct SourceDefaultAccessTests {
  @Test func bothLimitsChangeTogetherWithoutNewResourceGrants() {
    var policy = MCPPolicySnapshot(
      local: [.safari, .photos, .mail], remote: [.photos], photoPreviewAllowed: true,
      localContentSources: [.mail])
    policy.setSourceDefault(.full, for: .safari)
    #expect(policy.local == [.safari, .photos, .mail])
    #expect(policy.remote == [.photos, .safari])
    #expect(policy.localContentSources == [.mail, .safari])
    #expect(policy.remoteContentSources == [.safari])
    policy.setSourceDefault(.search, for: .safari)
    #expect(policy.localContentSources == [.mail])
    #expect(policy.remoteContentSources.isEmpty)
    #expect(policy.remote.contains(.safari))
    policy.setSourceDefault(.off, for: .safari)
    #expect(policy.local == [.mail, .photos])
    #expect(policy.remote == [.photos])
    #expect(policy.photoPreviewAllowed)
    #expect(policy.localAssistants.isEmpty)
  }

  @MainActor @Test func describesExistingPermissionEffects() {
    let text = SourceDefaultAccess.impact(for: .photos, level: .full, individual: false)
    #expect(text.contains("regain access immediately"))
    #expect(text.contains("shared local assistants"))
    #expect(text.contains("location"))
    let limited = SourceDefaultAccess.impact(for: .safari, level: .search, individual: true)
    #expect(limited.contains("selection of items"))
    #expect(!limited.contains("regain access"))
  }

  @Test func noImplicitPreviewsOrUnsupportedReaders() {
    var policy = MCPPolicySnapshot.empty
    policy.setSourceDefault(.search, for: .messages)
    #expect(policy == .empty)
    policy.setSourceDefault(.full, for: .whatsapp)
    #expect(policy == .empty)
    policy.setSourceDefault(.full, for: .photos)
    #expect(policy.local == [.photos] && policy.remote == [.photos])
    #expect(policy.localContentSources.isEmpty && policy.remoteContentSources.isEmpty)
    #expect(!policy.photoPreviewAllowed && policy.localPreviewSources(for: nil).isEmpty)
  }
}
