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

  @Test func unavailableChatReaderCannotBlockSavingOtherSources() {
    let policy = MCPPolicySnapshot(local: [.mail, .whatsapp], remote: [.mail, .whatsapp])
    let grant = paired()
    for target in [nil, grant] {
      var draft = AssistantDraft()
      #expect(draft.maximum(.whatsapp, grant: target) == .off)
      draft.set(.full, for: .whatsapp)
      #expect(draft.level(.whatsapp) == .off)
      draft.setAll(true, grant: target, policy: policy)
      #expect(draft.enabled == [.mail])
      draft.selections[.mail]?.resourceIDs = ["fixture"]
      #expect(draft.isValid)
      draft.selections[.whatsapp] = MCPResourceSelection(resourceIDs: ["previous"])
      draft.setAll(true, grant: target, policy: policy)
      #expect(draft.selections[.whatsapp]?.resourceIDs == ["previous"])
      draft.set(.off, for: .whatsapp)
      #expect(draft.enabled == [.mail])
      #expect(draft.isValid)
    }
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
    let disabled = AssistantDraft(grant: grant, policy: .empty)
    #expect(disabled.enabled.isEmpty)
    #expect(disabled.permitted(for: grant, policy: .empty))
    let enabled = MCPPolicySnapshot(local: [.messages], remote: [.messages])
    let pending = AssistantDraft(grant: grant, policy: enabled)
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

extension AssistantEditorTests {
  private func paired(pending: Bool = false) -> CloudAuthorizedGrant {
    CloudAuthorizedGrant(
      grantId: "grant", clientId: "client", clientName: "Assistant", deviceId: "mac",
      sources: [.messages], allowsPhotoPreview: false, expiresAt: Date().addingTimeInterval(600),
      requestedSources: pending ? [.messages, .mail] : [.messages], pendingApproval: pending)
  }

  @Test func existingConnectionStartsOffAndCanApproveANewSourceInPlace() throws {
    let grant = paired()
    var policy = MCPPolicySnapshot(local: [.messages], remote: [.messages])
    var draft = AssistantDraft(grant: grant, policy: policy)
    for source in MCPSource.allCases where source.isExpanded {
      #expect(draft.level(source) == .off)
      #expect(draft.maximum(source, grant: grant) == (source == .whatsapp ? .off : .full))
    }
    #expect(!draft.additionalApproval(for: grant))
    draft.set(.full, for: .mail)
    #expect(!draft.isComplete(.mail))
    #expect(!draft.permitted(for: grant, policy: policy))
    draft.selections[.mail]?.resourceIDs = ["inbox"]
    #expect(draft.permitted(for: grant, policy: policy))
    #expect(draft.additionalApproval(for: grant))
    try draft.prepare(&policy, remote: true)
    #expect(policy.remoteContentSources == [.mail])
    #expect(policy.remote == [.messages, .mail])
    #expect(policy.localContentSources == [.mail])
    #expect(policy.local == [.messages, .mail])
    #expect(policy.selections(for: grant.identity).isEmpty)
    #expect(!policy.photoPreviewAllowed)
    draft.legacy.insert(.photos)
    #expect(!draft.permitted(for: grant, policy: policy))
  }

  @Test func pendingRequestsCannotGrow() {
    let request = paired(pending: true)
    let policy = MCPPolicySnapshot(
      local: [.messages, .books, .mail], remote: [.messages, .books, .mail])
    var draft = AssistantDraft(grant: request, policy: policy)
    #expect(draft.maximum(.books, grant: request) == .off)
    #expect(draft.maximum(.mail, grant: request) == .search)
    draft.setAll(true, grant: request, policy: policy)
    #expect(draft.enabled == [.messages, .mail])
    #expect(draft.level(.mail) == .search)
    draft.selections[.mail]?.resourceIDs = ["inbox"]
    #expect(draft.permitted(for: request, policy: policy))
    draft.set(.full, for: .mail)
    #expect(!draft.permitted(for: request, policy: policy))
  }

  @Test func bulkChangesPreserveFullAndNeverPickResourcesOrUnrequestedLegacySources() {
    let policy = MCPPolicySnapshot(
      local: [.mail, .safari, .messages, .photos, .books],
      remote: [.mail, .safari, .messages, .photos],
      localContentSources: [.mail], remoteContentSources: [.mail])
    let grant = paired()
    var draft = AssistantDraft(grant: grant, policy: policy)
    draft.set(.full, for: .mail)
    draft.selections[.mail]?.resourceIDs = ["saved"]
    draft.setAll(true, grant: grant, policy: policy)
    #expect(draft.enabled == [.messages, .safari, .mail])
    #expect(draft.contentSources == [.mail])
    #expect(draft.selections[.mail]?.resourceIDs == ["saved"])
    #expect(draft.selections[.safari]?.resourceIDs == [])
    #expect(!draft.isValid)
    draft.setAll(false, grant: grant, policy: policy)
    #expect(draft.enabled.isEmpty)
    var local = AssistantDraft(local: .local(token: UUID().uuidString), policy: policy)
    local.setAll(true, grant: nil, policy: policy)
    #expect(local.level(.books) == .search)
    local.setAll(false, grant: nil, policy: policy)
    #expect(local.enabled == [.messages, .photos])
  }

  @Test func stagedFoldersAreCommittedOnlyWhenSelected() throws {
    var draft = AssistantDraft()
    let selected = UUID().uuidString
    draft.addedFolders = [selected: Data([1]), UUID().uuidString: Data([2])]
    draft.set(.search, for: .folders)
    draft.selections[.folders]?.resourceIDs = [selected]
    var policy = MCPPolicySnapshot()
    try draft.prepare(&policy, remote: false)
    #expect(policy.folderBookmarks == [selected: Data([1])])
    #expect(policy.remote.isEmpty)
  }
}

extension AssistantEditorTests {
  @Test func sourceSettingsExposeNewSourcesWithoutChangingAnExistingGrant() {
    let grant = paired()
    let policy = MCPPolicySnapshot(local: [.messages], remote: [.messages])
    let draft = AssistantDraft(grant: grant, policy: policy)
    let now = Date()
    for source in MCPSource.allCases where source.isExpanded {
      #expect(grant.canReview(source, on: "mac", at: now))
      #expect(draft.level(source) == .off)
    }
    #expect(grant.canReview(.messages, on: "mac", at: now))
    #expect(!grant.canReview(.photos, on: "mac", at: now))
    #expect(draft.enabled == [.messages])
    #expect(!draft.additionalApproval(for: grant))
    #expect(policy.selections(for: grant.identity).isEmpty)

    let pending = paired(pending: true)
    #expect(pending.canReview(.mail, on: "mac", at: now))
    #expect(!pending.canReview(.books, on: "mac", at: now))
  }

  @Test func sourceSettingsLinkOnlyToActiveConnectionsOnThisMac() {
    let now = Date(timeIntervalSince1970: 100)
    func make(
      _ id: String, expires: Date? = nil, revoked: Bool = false, revokedAt: Date? = nil
    ) -> CloudAuthorizedGrant {
      CloudAuthorizedGrant(
        grantId: id, clientId: "same", clientName: "Assistant", deviceId: "mac",
        sources: [.messages], allowsPhotoPreview: false,
        expiresAt: expires ?? now.addingTimeInterval(60), revokedAt: revokedAt, isRevoked: revoked)
    }
    let first = make("first")
    let second = make("second")
    let grants = [
      first, make("expired", expires: now), make("revoked", revoked: true),
      make("timestamp", revokedAt: now), second,
    ]
    for source in [MCPSource.messages, .mail] {
      let matches = grants.filter { $0.canReview(source, on: "mac", at: now) }
      #expect(matches.map(\.grantId) == ["first", "second"])
      #expect(!first.canReview(source, on: "other", at: now))
      #expect(!first.canReview(source, on: nil, at: now))
    }
    #expect(AssistantTarget.remote(first).id != AssistantTarget.remote(second).id)
    #expect(AssistantTarget.remote(first).title != AssistantTarget.remote(second).title)
  }
}

extension AssistantEditorTests {
  @Test func resourceLimitsAllowRemovingOldSelectionsOrTurningOff() throws {
    let ids = Set((1...250).map { "id-\($0)" })
    for source in [MCPSource.books, .podcasts, .mail, .whatsapp] {
      var draft = AssistantDraft()
      let fields: Set<String> =
        source == .books ? ["library"] : source == .podcasts ? ["saved"] : []
      var selection = MCPResourceSelection(resourceIDs: ids, fields: fields)
      draft.selections[source] = selection
      #expect(draft.isValid)
      #expect(draft.selectionLimitMessage == nil)
      #expect(draft.selectionHint(for: source)?.contains("Deselect") == true)
      #expect(!selection.canToggleResource("extra", for: source))
      #expect(selection.canToggleResource("id-1", for: source))
      selection.resourceIDs.insert("extra")
      draft.selections[source] = selection
      #expect(!draft.isValid)
      #expect(draft.selectionLimitMessage?.contains("250") == true)
      #expect(draft.selectionHint(for: source) == nil)
      #expect(draft.selectionLimitMessage?.contains(source.displayName) == true)
      #expect(selection.canToggleResource("extra", for: source))
      var policy = MCPPolicySnapshot.empty
      #expect(throws: MCPErrorPayload.sourceDenied()) {
        try draft.prepare(&policy, remote: true)
      }
      #expect(policy == .empty)
      draft.selections[source]?.resourceIDs.remove("extra")
      #expect(draft.isValid)
      draft.selections[source] = selection
      draft.set(.off, for: source)
      #expect(draft.isValid)
      #expect(draft.selections.isEmpty)
    }
    #expect(MCPResourceSelection.limit(for: .folders) == nil)
  }
}

extension AssistantEditorTests {
  @Test func unavailableChoicesRequireSuccessfulDiscoveryAndKeepOnlySelectedCategories() {
    var draft = AssistantDraft()
    draft.selections[.safari] = .init(resourceIDs: ["A", "B"], fields: ["history", "tabs"])
    let original = draft
    draft.removeUnavailableResources(for: .safari, catalog: nil)
    #expect(draft == original)
    draft.removeUnavailableResources(
      for: .safari,
      catalog: [
        .init(id: "A", title: "Profile", requiredField: "history"),
        .init(id: "C", title: "Tabs", requiredField: "tabs"),
      ])
    #expect(draft.selections[.safari]?.resourceIDs == ["A"])
    #expect(draft.selections[.safari]?.fields == ["history"])
    draft.removeUnavailableResources(for: .safari, catalog: [])
    #expect(!draft.isComplete(.safari))
  }

  @Test func removingUnavailableSafariHistoryNeverEnablesDormantTabs() {
    var draft = AssistantDraft()
    draft.selections[.safari] = .init(resourceIDs: ["A", "B", "gone"], fields: ["history"])
    let choices: [MCPReaderResource] = [
      .init(id: "A", title: "Default", requiredField: "history"),
      .init(id: "B", title: "Inactive", requiredField: "tabs"),
      .init(id: "C", title: "Selected", requiredField: "tabs"),
      .init(id: "D", title: "Work", requiredField: "history"),
    ]
    let before = draft
    draft.setSafariChoice("C", enabled: true, catalog: choices)
    #expect(draft == before)
    draft.removeUnavailableResources(for: .safari, catalog: choices)
    #expect(draft.selections[.safari]?.fields == ["history"])
    draft.setSafariChoice("D", enabled: true, catalog: choices)
    draft.setSafariChoice("A", enabled: false, catalog: choices)
    #expect(draft.selections[.safari]?.fields == ["history"])
    draft.setSafariChoice("C", enabled: true, catalog: choices)
    #expect(draft.selections[.safari]?.resourceIDs == ["C", "D"])
    #expect(draft.selections[.safari]?.fields == ["history", "tabs"])
    draft.setSafariChoice("D", enabled: false, catalog: choices)
    #expect(draft.selections[.safari]?.fields == ["tabs"])
  }
}
