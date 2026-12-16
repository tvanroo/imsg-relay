import Foundation
import RelayMCP
import RelayReadModel
import Testing

@testable import IMsgRelayApp

struct AssistantEditorTests {
  @Test func groupedCatalogIsComplete() {
    let sources = SourceGroup.allCases.flatMap(\.sources)
    #expect(Set(sources) == Set(MCPSource.allCases))
    #expect(sources.count == MCPSource.allCases.count)
  }

  @Test func newSelectionsRequireResourcesAndVisibleFields() {
    var draft = AssistantDraft()
    draft.set(.full, for: .callHistory)
    #expect(!draft.isValid)
    draft.selections[.callHistory]?.resourceIDs = ["phone"]
    draft.selections[.callHistory]?.fields = ["voicemail"]
    #expect(!draft.isValid)
    draft.selections[.callHistory]?.fields.insert("incoming")
    #expect(draft.isValid)
    draft.set(.search, for: .callHistory)
    #expect(draft.selections[.callHistory]?.fields == ["incoming"])
    #expect(!draft.contentSources.contains(.callHistory))
    draft.set(.off, for: .callHistory)
    #expect(draft.selections.isEmpty)
    draft.set(.search, for: .callHistory)
    #expect(!draft.isValid)
  }

  @Test func pairingNeverCreatesAnExpandedSelection() {
    let grant = CloudAuthorizedGrant(
      grantId: "first", clientId: "same", clientName: "Assistant", deviceId: "mac",
      sources: [.messages], allowsPhotoPreview: false, expiresAt: Date().addingTimeInterval(300),
      catalogRevision: 2, requestedSources: [.mail, .messages], requestedContentSources: [.mail],
      pendingApproval: true)
    let pending = AssistantDraft(grant: grant, policy: .empty)
    #expect(pending.selections.isEmpty)
    #expect(pending.enabled == [.messages])
    #expect(pending.contentSources.isEmpty)
    #expect(grant.identity != .remote(deviceID: "mac", grantID: "second"))
    #expect(grant.identity != .remote(deviceID: "other", grantID: "first"))
  }
}

extension AssistantEditorTests {
  @Test func podcastTranscriptIsNeverAStandaloneCategory() {
    var draft = AssistantDraft()
    draft.set(.full, for: .podcasts)
    draft.selections[.podcasts]?.resourceIDs = ["show"]
    draft.selections[.podcasts]?.fields = ["transcripts"]
    #expect(!draft.isValid)
    draft.selections[.podcasts]?.fields.insert("saved")
    #expect(draft.isValid)
    draft.set(.search, for: .podcasts)
    #expect(draft.selections[.podcasts]?.fields == ["saved"])
    draft.catalog = .legacy
    #expect(!draft.isValid)
  }

  @Test func staleCloudRevisionCannotTransferSelections() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = MCPPolicyStore(fileURL: root.appendingPathComponent("policy.json"))
    try store.update {
      $0.local = [.mail]
      $0.remote = [.mail]
      $0.localContentSources = [.mail]
      $0.remoteContentSources = [.mail]
    }
    func fixture(revision: Int, id: String = "grant") -> CloudAuthorizedGrant {
      CloudAuthorizedGrant(
        grantId: id, clientId: "same", clientName: "Assistant", deviceId: "mac",
        sources: [.mail], allowsPhotoPreview: false, expiresAt: Date().addingTimeInterval(300),
        grantRevision: revision, catalogRevision: 2, contentSources: [.mail],
        requestedSources: [.mail], requestedContentSources: [.mail])
    }
    let current = fixture(revision: 3)
    let selection = MCPResourceSelection(resourceIDs: ["synthetic"], canReadContent: true)
    try store.setSelections([.mail: selection], for: current.identity, grantRevision: 3)
    let stored = store.reload()
    #expect(AssistantDraft(grant: current, policy: stored).selections == [.mail: selection])
    for other in [
      fixture(revision: 2), fixture(revision: 4), fixture(revision: 3, id: "different"),
    ] {
      #expect(AssistantDraft(grant: other, policy: stored).selections.isEmpty)
    }
    try store.setSelections([:], for: current.identity)
    #expect(AssistantDraft(grant: current, policy: store.reload()).selections.isEmpty)
  }
}
