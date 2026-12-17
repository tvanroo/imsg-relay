import Foundation
import RelayReadModel
import Testing

@testable import IMsgRelayApp

@Suite("Source setup recovery")
struct SourceCheckRecoveryTests {
  @Test(arguments: MCPSource.allCases)
  func permissionRepairsMatchTheSource(_ source: MCPSource) {
    let denied = SourceReadiness.access(.denied, source: source)
    switch source {
    case .immich, .folders: #expect(denied?.repair(for: source) == nil)
    case .photos, .contacts: #expect(denied?.repair(for: source) == .libraryPrivacy)
    default: #expect(denied?.repair(for: source) == .diskAccess)
    }
    #expect(SourceReadiness.access(.restricted, source: source)?.repair(for: source) == nil)
    #expect(SourceReadiness.failure(ReaderError.unavailable).repair(for: source) == nil)
    #expect(SourceReadiness.failure(ReaderError.unsupported).repair(for: source) == nil)
    let unknown = SourceReadiness.access(.notDetermined, source: source)
    if source == .photos || source == .contacts {
      #expect(unknown?.repair(for: source) == .libraryPrivacy)
    } else {
      #expect(unknown?.repair(for: source) == nil)
    }
  }

  @Test @MainActor
  func currentResultsFollowNewChecksAndDropRevokedOrRemovedSources() async throws {
    let checks = SourceBulkChecks()
    let timestamp = Date(timeIntervalSince1970: 10)
    let original = SourceReadiness(.ready, "Sample", checkedAt: timestamp)
    checks.start([.folders, .mail])
    let id = try #require(checks.id)
    await checks.run(id) { _ in
      SourceSetupObservation(status: .authorized, result: original, photos: nil)
    } publish: { _, _ in
    }
    let originalResults = checks.results
    let authorized: [MCPSource: TCCAuthorizationStatus] = [
      .mail: .authorized, .folders: .authorized,
    ]
    #expect(
      checks.currentResults(readiness: originalResults, statuses: authorized) == originalResults)

    let removed = checks.currentResults(readiness: [.mail: original], statuses: authorized)
    #expect(removed == [.mail: original])
    let revoked = checks.currentResults(
      readiness: originalResults, statuses: [.mail: .authorized, .folders: .denied])
    #expect(revoked == [.mail: original])
    let expired = SourceReadiness(
      .restricted, "Choose again", checkedAt: timestamp.addingTimeInterval(1))
    let observed = checks.currentResults(
      readiness: [.folders: expired, .mail: original, .books: original],
      statuses: [.folders: .restricted, .mail: .authorized, .books: .authorized])
    #expect(observed == [.folders: expired, .mail: original])
    #expect(checks.results == originalResults)
  }

  @Test @MainActor
  func individualRecheckTakesPrecedenceOverAnInFlightBulkProbe() async throws {
    let checks = SourceBulkChecks()
    checks.start([.mail, .folders])
    let id = try #require(checks.id)
    let fresh = SourceReadiness(.ready, "Checked individually", checkedAt: .distantPast)
    let previous = SourceReadiness(.ready, "Before removal")
    var states: [MCPSource: SourceCheckContext] = [
      .folders: .init(result: previous, status: .authorized, bookmarks: ["old": Data([1])]),
      .mail: .init(result: nil, status: nil, bookmarks: [:]),
    ]
    await checks.run(id) { source in
      states[source]!
    } read: { source in
      // A single-source check completes and a folder is removed while their probes wait.
      if source == .mail {
        states[source] = .init(result: fresh, status: .authorized, bookmarks: [:])
      } else {
        states[source] = .init(result: nil, status: .notDetermined, bookmarks: [:])
      }
      return SourceSetupObservation(
        status: .authorized, result: SourceReadiness(.ready, "Late probe"), photos: nil)
    } publish: { _, _ in
      Issue.record("A superseded probe cannot replace the individual check")
    }
    #expect(checks.results[.mail] == fresh)
    #expect(checks.results[.folders]?.state == .configure)
    let displayed = checks.currentResults(readiness: [.mail: fresh], statuses: [.mail: .authorized])
    #expect(displayed == [.mail: fresh])
    #expect(checks.active == nil)
  }

  @Test @MainActor
  func skippedBatchDoesNotResurrectAnEarlierSuccess() async throws {
    let checks = SourceBulkChecks()
    checks.start([.photos])
    let id = try #require(checks.id)
    await checks.run(id) { _ in
      nil
    } publish: { _, _ in
      Issue.record("Missing settings should not publish a result")
    }
    let failure = try #require(checks.results[.photos])
    let older = SourceReadiness(.ready, "Old", checkedAt: failure.checkedAt.addingTimeInterval(-1))
    let newer = SourceReadiness(.ready, "New", checkedAt: failure.checkedAt.addingTimeInterval(1))
    let statuses: [MCPSource: TCCAuthorizationStatus] = [.photos: .authorized]
    #expect(
      checks.currentResults(readiness: [.photos: older], statuses: statuses)[.photos] == failure)
    #expect(
      checks.currentResults(readiness: [.photos: newer], statuses: statuses)[.photos] == newer)
  }
}
