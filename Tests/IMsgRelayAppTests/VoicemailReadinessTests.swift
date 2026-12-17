import Foundation
import RelayReadModel
import Testing

@testable import IMsgRelayApp

@Suite("Scoped voicemail diagnostics")
struct VoicemailReadinessTests {
  private static let scope = MCPResourceSelection(
    resourceIDs: ["phone"], fields: ["incoming", "voicemail"], canReadContent: true)

  private actor Calls: MCPScopedSourceReading {
    let transcript: String?
    let linkedPage: Int
    let changed: Bool
    private(set) var pages = 0
    private(set) var reads: [String] = []
    private var deadline: ContinuousClock.Instant?

    init(_ transcript: String?, linkedPage: Int = 1, changed: Bool = false) {
      self.transcript = transcript
      self.linkedPage = linkedPage
      self.changed = changed
    }

    func status() async -> TCCAuthorizationStatus { .authorized }

    func page(_ request: MCPScopedReadRequest) async throws -> MCPScopedPage {
      #expect(request.source == .callHistory)
      #expect(request.selection == VoicemailReadinessTests.scope)
      #expect(!request.contactsAllowed)
      #expect(request.limit == 1)
      #expect(request.query == "voicemail")
      if pages == 0 {
        #expect(request.cursor == nil)
        deadline = request.deadline
      } else {
        let cursor = String(pages)
        let deadline = self.deadline
        #expect(request.cursor == cursor)
        #expect(request.snapshot == "original")
        #expect(request.deadline == deadline)
      }
      pages += 1
      var candidates = [record("ordinary")]
      if pages == linkedPage { candidates.append(record("linked")) }
      if let query = request.query {
        candidates = candidates.filter { $0.matchesLiteralQuery(query) }
      }
      return MCPScopedPage(
        records: Array(candidates.prefix(request.limit)), nextCursor: String(pages),
        snapshot: changed && pages > 1 ? "changed" : "original")
    }

    func read(rawRecordKey: String, request: MCPScopedReadRequest) async throws
      -> NormalizedSourceRecord?
    {
      reads.append(rawRecordKey)
      let deadline = self.deadline
      #expect(request.selection == VoicemailReadinessTests.scope)
      #expect(!request.contactsAllowed)
      #expect(request.deadline == deadline)
      return record(rawRecordKey, text: rawRecordKey == "linked" ? transcript : nil)
    }

    private func record(_ key: String, text: String? = nil) -> NormalizedSourceRecord {
      NormalizedSourceRecord(
        source: .callHistory, rawRecordKey: key, timestamp: nil, title: "PRIVATE",
        snippet: key == "linked" ? "incoming · missed · 0s · voicemail" : "incoming · missed · 0s",
        hasPreview: false, searchableFields: [],
        payload: .callHistory(
          service: "Phone", direction: "incoming", outcome: "missed", durationSeconds: 0,
          participant: "PRIVATE", voicemailText: text),
        resourceID: "phone")
    }
  }

  @Test func opensOnlyLinkedCallAndRequiresUsableText() async {
    let cases: [(String?, SourceReadiness.State)] = [
      (nil, .limited), ("   ", .limited), ("Whisper transcription pending", .limited),
      ("Whisper transcription pending\n\nApple\nPRIVATE", .ready),
      ("Apple\nPRIVATE", .ready), ("Whisper\nPRIVATE", .ready),
    ]
    for (text, expected) in cases {
      let calls = Calls(text, linkedPage: 2)
      let result = await SourceReadinessProbe.sample(
        reader: calls, source: .callHistory, selection: Self.scope, contactsAllowed: true,
        kind: .voicemail)
      #expect(await calls.pages == 2)
      #expect(await calls.reads == ["linked"])
      #expect(result.state == expected)
      #expect(!result.detail.contains("PRIVATE"))
    }
  }

  @Test func changedOrExhaustedSearchDoesNotReadDetails() async {
    for changed in [true, false] {
      let calls = Calls("PRIVATE", linkedPage: changed ? 2 : 5, changed: changed)
      let result = await SourceReadinessProbe.sample(
        reader: calls, source: .callHistory, selection: Self.scope, kind: .voicemail)
      #expect(result.state == (changed ? .busy : .empty))
      #expect(await calls.pages == (changed ? 2 : 4))
      #expect(await calls.reads.isEmpty)
    }
  }

  @Test func missingGrantDoesNotSearch() async {
    var selection = Self.scope
    selection.canReadContent = false
    let calls = Calls("PRIVATE")
    let result = await SourceReadinessProbe.sample(
      reader: calls, source: .callHistory, selection: selection, kind: .voicemail)
    #expect(result.state == .configure)
    #expect(await calls.pages == 0)
    #expect(await calls.reads.isEmpty)
  }
}
