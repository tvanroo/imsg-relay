import Foundation
import RelayReadModel
import Testing

@testable import IMsgRelayApp

@Suite("Review setup in bulk results")
struct BulkSetupReviewTests {
  @Test func fixesStayInPlaceWithoutTreatingUnavailableFeaturesAsBroken() {
    let states: [MCPSource: SourceReadiness] = [
      .messages: .init(.reachable, "Readable"),
      .photos: .init(.permission, "Access required"),
      .folders: .init(.configure, "Choose a folder"),
      .whatsapp: .init(.unsupported, "Not in this build"),
      .contacts: .init(.ready, "Found"),
    ]
    let queue: [MCPSource] = [.messages, .photos, .folders, .whatsapp, .contacts, .mail, .books]
    let review = BulkSetupReview(queue: queue, completed: Set(queue.dropLast()), current: states)
    #expect(review.needsReview == [.photos, .folders, .mail])
    #expect(review.checked == 5)
    #expect(!review.needsReview.contains(.books))
    #expect(review.unavailable == [.whatsapp])
  }

  @Test func aStoreThatCannotBeReadYetCanBeCheckedAgain() {
    let review = BulkSetupReview(
      queue: [.notes], completed: [.notes],
      current: [.notes: .failure(ReaderError.unsupported)])
    #expect(review.needsReview == [.notes])
    #expect(review.unavailable.isEmpty)
    #expect(review.summary == "1 to review")
  }

  @Test @MainActor func invalidatedOfflineResultIsNotASkippedProbe() async throws {
    let checks = SourceBulkChecks()
    checks.start([.immich], includeImmich: true)
    let id = try #require(checks.id)
    let offline = SourceReadiness(.unavailable, "Offline")
    await checks.run(id) { _ in
      SourceSetupObservation(status: .authorized, result: offline, photos: nil)
    } publish: { _, _ in
    }
    let online = SourceReadiness(
      .ready, "Online", checkedAt: offline.checkedAt.addingTimeInterval(1))
    let retry = checks.currentResults(
      readiness: [.immich: online], statuses: [.immich: .authorized])
    #expect(retry[.immich] == online)
    #expect(checks.currentResults(readiness: [:], statuses: [:]).isEmpty)
  }

  @Test func individualRetryReplacesOnlyThatResult() {
    let queue: [MCPSource] = [.notes, .immich, .safari]
    var current: [MCPSource: SourceReadiness] = [
      .notes: .init(.empty, "Check a sample"),
      .immich: .init(.unavailable, "Offline"),
      .safari: .init(.limited, "Partial"),
    ]
    func snapshot() -> BulkSetupReview {
      BulkSetupReview(queue: queue, completed: Set(queue), current: current)
    }
    #expect(snapshot().needsReview == queue)
    current[.immich] = .init(.ready, "Connected")
    #expect(snapshot().needsReview == [.notes, .safari])
    current[.safari] = nil
    #expect(snapshot().checked == 2)
    #expect(snapshot().needsReview == [.notes, .safari])
  }
}
