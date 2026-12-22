import Foundation
import RelayMCP
import RelayReadModel
import Testing

@testable import IMsgRelayApp

@MainActor
struct PairingSelectionTests {
  private let sources: Set<MCPSource> = [.messages, .mail, .photos, .books, .folders]
  private var request: CloudPairingRequest {
    CloudPairingRequest(
      requestId: "request", pairCode: "", clientId: "client", origin: "https://assistant.invalid",
      requestedSources: sources, requestsPhotoPreview: true, expiresAt: .distantFuture,
      requestsAssistantSend: true, requestsAssistantReceive: true,
      grantId: UUID().uuidString.lowercased(), requestedContentSources: [.mail])
  }

  @Test func firstGeminiApprovalIncludesEveryEnabledSource() throws {
    let enabled = Set(MCPSource.allCases).subtracting([.whatsapp])
    let policy = MCPPolicySnapshot(local: enabled, remote: enabled)
    let incoming = CloudPairingRequest(
      requestId: "first", pairCode: "", clientId: "google",
      origin: "https://oauth-redirect.googleusercontent.com", requestedSources: enabled,
      requestsPhotoPreview: false, expiresAt: .distantFuture, grantId: "first", clientName: "Gemini"
    )
    var draft = DirectPairingDraft()
    draft.apply(.readOnly, in: policy)
    var selection = PairingSelection.starting(
      from: draft, policy: policy, sources: policy.supportedRemoteSources)
    selection.catalog = Dictionary(
      uniqueKeysWithValues: enabled.filter(\.isExpanded).map { source in
        let resource = MCPReaderResource(
          id: "sample", title: "Sample", requiredField: source == .safari ? "history" : nil)
        return (source, [resource])
      })
    let result = try #require(selection.decision(for: incoming, policy: policy))
    #expect(result.access.sources == enabled)
    #expect(result.access.sources.count == 12)
    #expect(result.access.contentSources.isEmpty)
    #expect(result.unavailable.isEmpty)
  }

  @Test(arguments: AssistantPermissionPreset.allCases)
  func scopedApproval(preset: AssistantPermissionPreset) throws {
    let policy = MCPPolicySnapshot(
      local: sources, remote: sources, photoPreviewAllowed: true,
      localContentSources: [.mail, .books],
      remoteContentSources: [.mail, .books])
    let incoming = request
    var selection = PairingSelection(preset: preset, available: sources)
    #expect(selection.decision(for: incoming, policy: policy) == nil)
    selection.catalog = [
      .mail: [MCPReaderResource(id: "mailbox", title: "Mailbox")],
      .books: [MCPReaderResource(id: "book", title: "Book")],
    ]
    let result = try #require(selection.decision(for: incoming, policy: policy))
    #expect(result.unavailable == [.folders])
    #expect(result.access.sources == sources.subtracting([.folders]))
    #expect(result.access.contentSources == (preset == .fullAccess ? [.mail] : []))
    #expect(result.access.preview == preset.allowsPreviews)
    #expect(result.access.assistantSend == preset.allowsSending)
    #expect(result.access.assistantReceive == preset.allowsReceiving)
    #expect(result.selections[.mail]?.resourceIDs == ["mailbox"])
    #expect(result.selections[.books]?.canReadContent == false)

    selection.excluded = [.photos, .mail]
    let adjusted = try #require(selection.decision(for: incoming, policy: policy))
    #expect(!adjusted.access.preview)
    #expect(adjusted.access.contentSources.isEmpty)
    #expect(adjusted.selections[.mail] == nil)
    #expect(adjusted.access.sources == [.messages, .books])
  }

  @Test func copiedExceptionsDoNotEnableOtherSources() throws {
    let policy = MCPPolicySnapshot(local: sources, remote: sources)
    var draft = DirectPairingDraft()
    draft.apply(.fullAccess, in: policy)
    draft.customize()
    var selection = PairingSelection.starting(from: draft, policy: policy, sources: sources)
    selection.catalog = [.mail: [MCPReaderResource(id: "mailbox", title: "Mailbox")]]
    let result = try #require(selection.decision(for: request, policy: policy))
    #expect(result.access.sources == [.messages, .photos])
    #expect(result.access.assistantSend)
    #expect(result.selections.isEmpty)
  }

  @Test func emptyAndOversizedSelectionsStayOff() throws {
    let policy = MCPPolicySnapshot(local: [.mail], remote: [.mail])
    let mailboxes = (0...MCPResourceSelection.maximumSelectedResources).map {
      MCPReaderResource(id: String($0), title: "Folder")
    }
    let selection = PairingSelection(catalog: [.mail: mailboxes], available: sources)
    let result = try #require(selection.decision(for: request, policy: policy))
    #expect(result.unavailable == [.mail])
    #expect(result.access.sources.isEmpty)
    #expect(!result.canApprove)
  }
}
