#if os(macOS)
  import Foundation
  import IMsgRelayCore
  import Testing
  @testable import RelayReadModel

  actor SyntheticMailbox {
    enum Scenario: Sendable {
      case normal, offline, uncertain
      case delete(URL)
      case withdraw(VoicemailGmailArchive, VoicemailAudioReview)
      case withdrawAtInsert(VoicemailGmailArchive, VoicemailAudioReview)
    }
    var copies = [Data]()
    var requestedLabels = [String]()
    func requested(_ names: [String]) { requestedLabels += names }
    func record(_ data: Data) { copies.append(data) }

    struct Client: GmailAPIClient {
      let check: VoicemailGmailArchive.Authorize
      let mailbox: SyntheticMailbox
      let scenario: Scenario
      func ensureLabels(names: [String], clientID: String) async throws -> [String: String] {
        #expect(names.count == 1)
        await mailbox.requested(names)
        if case .offline = scenario { throw URLError(.notConnectedToInternet) }
        if case .withdraw(let store, let review) = scenario {
          await store.decide(review, approvedDigest: nil)
        }
        if case .delete(let db) = scenario {
          try ReaderFixture.database(db, "UPDATE ZSTOREDMESSAGE SET ZDATEDELETED=123")
        }
        return [try #require(names.first): "label"]
      }

      func importMessage(rawMime: Data, labelIDs: [String], threadID: String?, clientID: String)
        async throws -> GmailImportResult
      {
        #expect(labelIDs == ["label"])
        #expect(threadID == nil)
        if case .withdrawAtInsert(let store, let review) = scenario {
          await store.decide(review, approvedDigest: nil)
        }
        try await check()
        await mailbox.record(rawMime)
        if case .uncertain = scenario { throw URLError(.timedOut) }
        return GmailImportResult(messageID: "copy", threadID: "thread")
      }
    }
  }
#endif
