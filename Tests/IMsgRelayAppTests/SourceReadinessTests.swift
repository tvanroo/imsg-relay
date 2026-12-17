import Foundation
import RelayReadModel
import Testing

@testable import IMsgRelayApp

@Suite("Source setup checks")
struct SourceReadinessTests {
  @Test(arguments: MCPSource.allCases)
  func distinctAccessStates(_ source: MCPSource) {
    #expect(!source.setupCheckHint.isEmpty)
    #expect(SourceReadiness.access(.authorized, source: source) == nil)
    #expect(SourceReadiness.access(.denied, source: source)?.state == .permission)
    let restricted: SourceReadiness.State =
      source.isExpanded && source != .folders ? .unsupported : .restricted
    #expect(SourceReadiness.access(.restricted, source: source)?.state == restricted)
    let missing = SourceReadiness.access(.notDetermined, source: source)
    switch source {
    case .folders: #expect(missing?.state == .configure)
    case .contacts, .photos: #expect(missing?.state == .permission)
    default: #expect(missing?.state == .missing)
    }
  }

  private struct UnexpectedCheck: TCCAuthorizationChecking {
    func status(for source: MCPSource) async -> TCCAuthorizationStatus {
      Issue.record("An unsupported source must not probe permissions")
      return .denied
    }
  }

  @Test func unsupportedBuildDoesNotRequestAccessOrSuggestSync() async throws {
    let source = MCPSource.whatsapp
    let reason = try #require(SourceReadiness.unsupportedInBuild(source))
    let probe = SourceReadinessProbe(
      source: source, messagesPath: nil, photosPath: "", bookmarks: [:], checker: UnexpectedCheck())
    let (status, result) = await probe.check()
    #expect(status == .restricted)
    #expect(result.state == .unsupported)
    #expect(result.repair(for: source) == nil)
    #expect(result.detail == reason.detail)
    #expect(result.detail.contains("WhatsApp"))
    #expect(result.detail.contains("this version"))
    #expect(!result.detail.contains("sync"))
    #expect(source.setupCheckHint == result.detail)
    #expect(source.descriptionText == result.detail)
    #expect(!source.permissionRequirementLabel.contains("Full Disk Access"))
    #expect(SourceReadiness.access(status, source: source)?.detail == result.detail)
    #expect(SourceReadiness.resourceList(true, source: source).state == .unsupported)
  }

  @Test(arguments: [MCPSource.safari, .callHistory, .mail, .podcasts, .books])
  func resourceListIsNotAnItemCheck(_ source: MCPSource) {
    #expect(SourceReadiness.unsupportedInBuild(source) == nil)
    let result = SourceReadiness.resourceList(true, source: source)
    #expect(result.state == .reachable)
    #expect(result.detail == source.setupResourceDescription)
    #expect(SourceReadiness.resourceList(false, source: source).state == .empty)
  }

  @Test func diagnosisIsSpecificAndRedacted() {
    let cases: [(ReaderError, SourceReadiness.State)] = [
      (.denied, .permission), (.invalid, .unsupported), (.unavailable, .missing),
      (.tooLarge, .limited), (.busy, .busy), (.unsupported, .unsupported),
    ]
    for (error, state) in cases {
      #expect(SourceReadiness.failure(error).state == state)
    }
    let error = NSError(
      domain: "fixture", code: 422, userInfo: [NSLocalizedDescriptionKey: "PRIVATE-MARKER"])
    #expect(!SourceReadiness.failure(error).detail.contains("PRIVATE-MARKER"))
    #expect(SourceReadiness.sample(false, detail: "PRIVATE-MARKER").state == .empty)
    #expect(SourceReadiness.sample(true, detail: "Available").state == .ready)
  }

  private actor Reader: MCPScopedSourceReading {
    let resourceID: String?
    let body: String?
    let access: TCCAuthorizationStatus
    private(set) var pages = 0
    private(set) var reads = 0

    init(
      resourceID: String? = "box", body: String? = nil, access: TCCAuthorizationStatus = .authorized
    ) {
      self.resourceID = resourceID
      self.body = body
      self.access = access
    }

    func status() async -> TCCAuthorizationStatus { access }

    func page(_ request: MCPScopedReadRequest) async throws -> MCPScopedPage {
      pages += 1
      #expect(request.limit == 1)
      #expect(request.source == .mail)
      #expect(request.selection.resourceIDs == ["box"])
      #expect(!request.contactsAllowed)
      return MCPScopedPage(
        records: resourceID.map { [record(resource: $0, body: nil)] } ?? [],
        nextCursor: nil, snapshot: "snapshot")
    }

    func read(rawRecordKey: String, request: MCPScopedReadRequest) async throws
      -> NormalizedSourceRecord?
    {
      reads += 1
      #expect(request.selection.canReadContent)
      return record(resource: "box", body: body)
    }

    private func record(resource: String, body: String?) -> NormalizedSourceRecord {
      NormalizedSourceRecord(
        source: .mail, rawRecordKey: "key", timestamp: nil,
        title: "PRIVATE-MARKER", snippet: "", hasPreview: false, searchableFields: [],
        payload: .mail(
          from: "fixture", mailbox: "fixture", bodyText: body, bodyAvailable: body != nil),
        resourceID: resource)
    }
  }

  @Test func checkHonorsScopeAndStopsAtMetadata() async {
    let reader = Reader(body: "PRIVATE-MARKER")
    let empty = await SourceReadinessProbe.sample(
      reader: reader, source: .mail,
      selection: MCPResourceSelection(resourceIDs: []))
    #expect(empty.state == .configure)
    #expect(await reader.pages == 0)
    let result = await SourceReadinessProbe.sample(
      reader: reader, source: .mail,
      selection: MCPResourceSelection(resourceIDs: ["box"]), contactsAllowed: true)
    #expect(result.state == .ready)
    #expect(!result.detail.contains("PRIVATE-MARKER"))
    #expect(await reader.pages == 1)
    #expect(await reader.reads == 0)
  }

  @Test func unavailableOrDisallowedResourcesNeverReachDetail() async {
    let selection = MCPResourceSelection(resourceIDs: ["box"], canReadContent: true)
    let readers: [(Reader, SourceReadiness.State)] = [
      (Reader(resourceID: nil), .empty),
      (Reader(resourceID: "other"), .unsupported),
      (Reader(access: .denied), .permission),
    ]
    for (reader, state) in readers {
      let result = await SourceReadinessProbe.sample(
        reader: reader, source: .mail, selection: selection)
      #expect(result.state == state)
      #expect(await reader.reads == 0)
    }
  }

  @Test func fullContentCheckDistinguishesBodyFromMetadata() async {
    let selection = MCPResourceSelection(resourceIDs: ["box"], canReadContent: true)
    for text: String? in [nil, "PRIVATE-MARKER"] {
      let reader = Reader(body: text)
      let result = await SourceReadinessProbe.sample(
        reader: reader, source: .mail, selection: selection)
      #expect(result.state == (text == nil ? .limited : .ready))
      #expect(!result.detail.contains("PRIVATE-MARKER"))
      #expect(await reader.reads == 1)
    }
  }
}
