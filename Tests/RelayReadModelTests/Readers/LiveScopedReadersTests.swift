#if os(macOS)
  import Foundation
  import Testing
  @testable import RelayReadModel

  struct LiveScopedReadersTests {
    private static let fields: [MCPSource: Set<String>] = [
      .safari: ["history", "tabs", "reading_list", "bookmarks"],
      .callHistory: ["incoming", "outgoing", "voicemail"],
      .whatsapp: [], .mail: [], .folders: [],
      .podcasts: ["playback", "saved", "queue", "transcripts"],
      .books: ["library", "highlights", "notes"],
    ]

    @Test func registryOnlyContainsNewSources() {
      let expected = Set(MCPSource.allCases.filter(\.isExpanded))
      #expect(expected == Set(Self.fields.keys))
      let current = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
      // Construction only. Never invoke a default adapter on a developer's Mac.
      let readers = LiveScopedReaders.make()
      if [14, 15, 26, 27].contains(current) {
        #expect(Set(readers.keys) == expected)
      } else {
        #expect(Set(readers.keys) == [.folders])
      }
      for (source, fields) in Self.fields {
        #expect(Set(LiveScopedReaders.fields(for: source)) == fields)
      }
    }

    @Test func buildSupportMatchesProductionLayouts() async {
      let known = Set(MCPSource.allCases).subtracting([.whatsapp])
      for major in [14, 15, 26, 27] {
        #expect(LiveScopedReaders.supportedSources(macOSMajor: major) == known)
      }
      let publicOnly = Set(MCPSource.allCases.filter { !$0.isExpanded }).union([.folders])
      #expect(LiveScopedReaders.supportedSources(macOSMajor: 99) == publicOnly)
      #expect(!LiveScopedReaders.isSupportedInBuild(.whatsapp))
      #expect(WhatsAppReader.productionLayouts.isEmpty)
      let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      let reader = WhatsAppReader(url: missing, appInfo: missing)
      #expect(await reader.status() == .restricted)
    }

    @Test func unavailableSourcesDoNotReadOrCreateStores() async throws {
      let missing = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        .appendingPathComponent(UUID().uuidString)
      let readers: [MCPSource: any MCPScopedSourceReading] = [
        .safari: SafariReader(roots: [missing]),
        .callHistory: CallHistoryReader(url: missing),
        .whatsapp: WhatsAppReader(url: missing, appInfo: missing),
        .mail: MailReader(root: missing),
        .podcasts: PodcastsReader(group: missing),
        .books: BooksReader(documents: missing),
        .folders: FoldersReader(),
      ]
      for (source, reader) in readers {
        #expect(await reader.status() != .authorized)
        let searchOnly = ReaderFixture.request(
          source, ids: ["missing"], fields: Self.fields[source] ?? [], query: "fixture")
        let summary = try? await reader.page(searchOnly)
        #expect(summary?.records.isEmpty != false)
        let detail = try? await reader.read(rawRecordKey: "missing", request: searchOnly)
        #expect(detail == nil)

        let empty = ReaderFixture.request(
          source, ids: [], fields: Self.fields[source] ?? [], full: true)
        let emptyPage = try? await reader.page(empty)
        #expect(emptyPage?.records.isEmpty != false)
        let invalid = try? await reader.read(rawRecordKey: "missing", request: empty)
        #expect(invalid == nil)
      }
      #expect(!FileManager.default.fileExists(atPath: missing.path))
    }
  }
#endif
