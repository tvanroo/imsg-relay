import Foundation
import RelayMCP
import RelayReadModel
import Testing

@testable import IMsgRelayApp

@MainActor
struct AssistantLocationDefaultsTests {
  @Test func fullUsesRequestedLocationsWithoutReplacingExceptions() {
    let sources: Set<MCPSource> = [.messages, .books, .mail, .folders, .podcasts]
    let grant = CloudAuthorizedGrant(
      grantId: "one", clientId: "test", clientName: "Test", deviceId: "mac",
      sources: [.messages], allowsPhotoPreview: false, expiresAt: .distantFuture,
      catalogRevision: 2, requestedSources: sources.subtracting([.podcasts]),
      requestedContentSources: [.mail, .books])
    let policy = MCPPolicySnapshot(
      local: sources, remote: sources, localContentSources: [.mail, .books],
      remoteContentSources: [.mail])
    var saved = AssistantDraft(grant: grant, policy: policy)
    let item = MCPReaderResource(id: "first", title: "First")
    let catalog: [MCPSource: [MCPReaderResource]] = [
      .mail: [item], .books: [item], .folders: [item], .podcasts: [item],
    ]
    let draft = saved.fullAccess(grant: grant, policy: policy, catalog: catalog)
    #expect(draft.enabled == [.messages, .mail, .books])
    #expect(draft.contentSources == [.mail])
    #expect(draft.permitted(for: grant, policy: policy))
    saved.selections[.mail] = MCPResourceSelection(resourceIDs: ["existing"])
    let limited = saved.fullAccess(grant: grant, policy: policy, catalog: catalog)
    #expect(limited.selections[.mail]?.resourceIDs == ["existing"])
    #expect(limited.level(.mail) == .search)
    #expect(saved.fullAccess(grant: grant, policy: policy, catalog: [:]).level(.books) == .off)
  }
}
