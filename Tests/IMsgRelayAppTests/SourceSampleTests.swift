import Foundation
import RelayReadModel
import Testing

@testable import IMsgRelayApp

@Suite("Scoped source diagnostics")
struct SourceSampleTests {
  @Test func folderCheckForcesRefreshWithoutBookmarkChange() {
    let bookmarks = ["one": Data([1])]
    let first = FolderRefreshKey(bookmarks: bookmarks, checkedAt: Date(timeIntervalSince1970: 1))
    let retry = FolderRefreshKey(bookmarks: bookmarks, checkedAt: Date(timeIntervalSince1970: 2))
    #expect(first != retry)
    #expect(first != FolderRefreshKey(bookmarks: [:], checkedAt: first.checkedAt))
  }

  @Test func savedSelectionOnlyNarrows() {
    let allowed = MCPReaderResource(id: "one", title: "PRIVATE", requiredField: "tabs")
    let other = MCPReaderResource(id: "other", title: "PRIVATE", requiredField: "history")
    let selection = MCPResourceSelection(
      resourceIDs: ["one", "two"], fields: ["history", "tabs"],
      bookmarks: ["one": Data([1]), "two": Data([2])], canReadContent: true)
    for source in MCPSource.allCases where source.isExpanded {
      let offered = SourceSampleKind.options(
        for: source, selection: selection, resource: other, contactsAllowed: true)
      #expect(offered.isEmpty)
    }
    let tabs = SourceSampleKind.metadata.scope(
      source: .safari, selection: selection, resource: allowed, contactsAllowed: false)
    #expect(tabs == MCPResourceSelection(resourceIDs: ["one"], fields: ["tabs"]))
    let wrongCategory = MCPReaderResource(id: "one", title: "PRIVATE", requiredField: "bookmarks")
    #expect(
      SourceSampleKind.item.scope(
        source: .safari, selection: selection, resource: wrongCategory, contactsAllowed: false)
        == nil)
    let root = SourceSampleKind.item.scope(
      source: .folders, selection: selection, resource: allowed, contactsAllowed: false)
    #expect(
      root
        == MCPResourceSelection(
          resourceIDs: ["one"], bookmarks: ["one": Data([1])], canReadContent: true))
  }

  @Test func categoryChecksNeverAddContentOrExtraFields() {
    let resource = MCPReaderResource(id: "one", title: "PRIVATE")
    for source in [MCPSource.books, .podcasts] {
      for full in [true, false] {
        let selection = MCPResourceSelection(
          resourceIDs: ["one"], fields: Set(LiveScopedReaders.fields(for: source)),
          canReadContent: full)
        let options = SourceSampleKind.options(
          for: source, selection: selection, resource: resource, contactsAllowed: false)
        let expected: [SourceSampleKind] =
          source == .books
          ? [.library, .highlights, .notes]
          : full ? [.playback, .saved, .transcript] : [.playback, .saved]
        #expect(options == expected)
        for kind in options {
          let narrowed = kind.scope(
            source: source, selection: selection, resource: resource, contactsAllowed: false)
          #expect(narrowed?.fields.isSubset(of: selection.fields) == true)
          #expect(narrowed?.fields.contains("queue") == false)
          if kind != .transcript { #expect(narrowed?.fields.count == 1) }
          #expect(
            narrowed?.canReadContent == (full && [.highlights, .notes, .transcript].contains(kind)))
        }
      }
    }
  }

  @Test func callMetadataDoesNotImplySeparateApprovals() {
    let phone = MCPReaderResource(id: "phone", title: "Phone")
    let calls = MCPResourceSelection(
      resourceIDs: ["phone"], fields: ["incoming", "outgoing", "voicemail"], canReadContent: true)
    #expect(
      SourceSampleKind.caller.scope(
        source: .callHistory, selection: calls, resource: phone, contactsAllowed: false) == nil)
    let names = SourceSampleKind.caller.scope(
      source: .callHistory, selection: calls, resource: phone, contactsAllowed: true)
    #expect(
      names == MCPResourceSelection(resourceIDs: ["phone"], fields: ["incoming", "outgoing"]))
    let text = SourceSampleKind.voicemail.scope(
      source: .callHistory, selection: calls, resource: phone, contactsAllowed: false)
    #expect(text?.fields == ["incoming", "voicemail"])
    #expect(text?.canReadContent == true)
    var limited = calls
    limited.canReadContent = false
    #expect(
      SourceSampleKind.voicemail.scope(
        source: .callHistory, selection: limited, resource: phone, contactsAllowed: true) == nil)
  }

  private struct LargeLibrary: MCPScopedSourceReading {
    func status() async -> TCCAuthorizationStatus { .authorized }
    func page(_ request: MCPScopedReadRequest) async throws -> MCPScopedPage {
      throw MCPErrorPayload.resultTooLarge()
    }
    func read(rawRecordKey: String, request: MCPScopedReadRequest) async throws
      -> NormalizedSourceRecord?
    {
      Issue.record("An oversized sample must stop before detail lookup")
      return nil
    }
  }

  @Test func oversizedSavedActivityExplainsHowToNarrowPodcastAccess() async {
    let saved = MCPResourceSelection(resourceIDs: ["PRIVATE"], fields: ["saved"])
    let result = await SourceReadinessProbe.sample(
      reader: LargeLibrary(), source: .podcasts, selection: saved, kind: .saved)
    #expect(result.state == .limited)
    #expect(result.detail.contains("fewer shows"))
    #expect(result.detail.contains("turn off Saved"))
    #expect(!result.detail.contains("PRIVATE"))
    let playback = await SourceReadinessProbe.sample(
      reader: LargeLibrary(), source: .podcasts,
      selection: MCPResourceSelection(resourceIDs: ["PRIVATE"], fields: ["playback"]),
      kind: .playback)
    #expect(!playback.detail.contains("saved episodes"))
  }

  private actor Fixture: MCPScopedSourceReading {
    private(set) var lookups: [Bool] = []
    let payload: NormalizedSourceRecord.Payload
    let enriched: NormalizedSourceRecord.Payload?
    let changed: Bool
    init(
      _ payload: NormalizedSourceRecord.Payload,
      enriched: NormalizedSourceRecord.Payload? = nil, changed: Bool = false
    ) {
      self.payload = payload
      self.enriched = enriched
      self.changed = changed
    }
    func status() async -> TCCAuthorizationStatus { .authorized }
    func page(_ request: MCPScopedReadRequest) async throws -> MCPScopedPage {
      lookups.append(request.contactsAllowed)
      #expect(request.limit == 1)
      return MCPScopedPage(
        records: [record(request, useExtra: request.contactsAllowed)], nextCursor: nil,
        snapshot: request.contactsAllowed && changed ? "changed" : "initial")
    }
    func read(rawRecordKey: String, request: MCPScopedReadRequest) async throws
      -> NormalizedSourceRecord?
    {
      #expect(!request.contactsAllowed)
      #expect(request.selection.canReadContent)
      return record(request, useExtra: true)
    }
    private func record(_ request: MCPScopedReadRequest, useExtra: Bool) -> NormalizedSourceRecord {
      NormalizedSourceRecord(
        source: request.source, rawRecordKey: "key", timestamp: nil,
        title: "PRIVATE", snippet: "", hasPreview: false, searchableFields: [],
        payload: useExtra ? enriched ?? payload : payload, resourceID: "one")
    }
  }

  @Test func compareSameCallWithoutReadingVoicemail() async {
    func call(_ handle: String) -> NormalizedSourceRecord.Payload {
      .callHistory(
        service: "Phone", direction: "incoming", outcome: "answered", durationSeconds: 1,
        participant: handle, voicemailText: nil)
    }
    for (name, changed, state) in [
      ("PRIVATE", false, SourceReadiness.State.ready), ("masked", false, .limited),
      ("PRIVATE", true, .busy),
    ] {
      let reader = Fixture(call("masked"), enriched: call(name), changed: changed)
      let result = await SourceReadinessProbe.sample(
        reader: reader, source: .callHistory,
        selection: MCPResourceSelection(resourceIDs: ["one"], fields: ["incoming"]),
        contactsAllowed: true, kind: .caller)
      #expect(await reader.lookups == [false, true])
      #expect(result.state == state)
      #expect(!result.detail.contains("PRIVATE"))
    }
  }

  @Test func sampleDoesNotSubstituteAnotherAttribute() async {
    let episode = Fixture(
      .podcasts(
        show: "PRIVATE", lastPlayedAt: "played", positionSeconds: nil, saved: true,
        queuePosition: nil, transcriptText: nil))
    for kind in [SourceSampleKind.playback, .saved] {
      let result = await SourceReadinessProbe.sample(
        reader: episode, source: .podcasts,
        selection: MCPResourceSelection(resourceIDs: ["one"], fields: ["playback", "saved"]),
        kind: kind)
      #expect(result.state == (kind == .playback ? .limited : .ready))
      #expect(!result.detail.contains("PRIVATE"))
    }
    let book = Fixture(
      .books(
        author: "PRIVATE", kind: "highlight", highlight: "PRIVATE", note: nil, chapter: nil))
    let note = await SourceReadinessProbe.sample(
      reader: book, source: .books,
      selection: MCPResourceSelection(
        resourceIDs: ["one"], fields: ["notes"], canReadContent: true),
      kind: .notes)
    #expect(note.state == .unsupported)
    #expect(!note.detail.contains("PRIVATE"))
  }
}

extension SourceSampleTests {
  @Test func largeAnnotationCheckKeepsTitleOption() async {
    let selection = MCPResourceSelection(resourceIDs: ["PRIVATE"], fields: ["highlights"])
    let result = await SourceReadinessProbe.sample(
      reader: LargeLibrary(), source: .books, selection: selection, kind: .highlights)
    #expect(result.state == .limited)
    #expect(result.detail.contains("another book"))
    #expect(result.detail.contains("Book title"))
    #expect(!result.detail.contains("PRIVATE"))
  }
}
