import Foundation
import RelayMCP
import RelayReadModel
import Testing

@testable import IMsgRelayApp

@MainActor
struct CloudAccessSyncTests {
  @Test func transientFailureRecoversOnce() async throws {
    var calls = 0
    var delays = [Duration]()
    let result = try await CloudAccessSync.withRetry(
      current: { true }, sleep: { delays.append($0) },
      operation: {
        calls += 1
        if calls == 1 { throw URLError(.timedOut) }
        return 17
      })
    #expect(result == 17)
    #expect(calls == 2)
    #expect(delays == [.seconds(1)])
  }

  @Test func respectsServerDelayAndStopsAfterOneReplay() async {
    var calls = 0
    var delays = [Duration]()
    do {
      try await CloudAccessSync.withRetry(
        current: { true }, sleep: { delays.append($0) },
        operation: {
          calls += 1
          throw LiveCloudClientError.httpError(statusCode: 503, code: nil, retryAfterSeconds: 3)
        })
    } catch {
      #expect(CloudAccessSync.failure(error, expanded: true) == .temporary)
    }
    #expect(calls == 2)
    #expect(delays == [.seconds(3)])
  }

  @Test func stalePermissionsCancelPendingReplay() async {
    var calls = 0
    var current = true
    do {
      try await CloudAccessSync.withRetry(
        current: { current }, sleep: { _ in current = false },
        operation: {
          calls += 1
          throw URLError(.networkConnectionLost)
        })
    } catch { #expect(error is CancellationError) }
    #expect(calls == 1)
  }

  @Test func rejectionsAndLongDelaysNeverLoop() async {
    let failures: [any Error] = [
      CloudBridgeError.invalidPolicy("Server rejected policy."),
      CloudBridgeError.licenseNotActive(.active), CloudBridgeError.invalidCredentials,
      CloudBridgeError.staleGrantRevision, URLError(.serverCertificateUntrusted),
      LiveCloudClientError.rateLimited(retryAfterSeconds: 60),
    ]
    for failure in failures {
      var calls = 0
      do {
        try await CloudAccessSync.withRetry(
          current: { true }, sleep: { _ in Issue.record("Unexpected delay") },
          operation: {
            calls += 1
            throw failure
          })
      } catch {
        #expect(calls == 1)
      }
    }
    #expect(CloudAccessSync.failure(failures[0], expanded: true) == .unavailable)
    #expect(CloudAccessSync.failure(failures[0], expanded: false) == .unconfirmed)
    #expect(CloudAccessSync.failure(failures[1], expanded: true) == .unavailable)
    #expect(CloudAccessSync.failure(failures[2], expanded: true) == .account)
    #expect(
      CloudAccessSync.failure(CloudBridgeError.licenseNotActive(.paused), expanded: true)
        == .account)
    #expect(CloudAccessSync.unavailable.action == "Check again")
    #expect(CloudAccessSync.temporary.action == "Try again")
  }

  @Test func onlyCurrentDeviceCanConfirmExactSourceAndContentChoices() {
    let policy = MCPPolicySnapshot(
      local: [.messages, .mail], remote: [.messages, .mail], localContentSources: [.mail],
      remoteContentSources: [.mail])
    func slot(_ id: String, catalog: Int = 2, content: Set<MCPSource> = [.mail]) -> CloudSlotSummary
    {
      CloudSlotSummary(
        deviceId: id, slot: 1, lastSeen: nil, remoteSources: policy.remote,
        isCurrentDevice: true, remoteContentSources: content, catalogRevision: catalog)
    }
    for entries in [
      [], [slot("other")], [slot("mac", catalog: 1)], [slot("mac", content: [])],
      [slot("mac"), slot("mac")],
    ] {
      #expect(!CloudAccessSync.matches(policy, deviceID: "mac", slots: entries))
    }
    #expect(CloudAccessSync.matches(policy, deviceID: "mac", slots: [slot("mac")]))
  }
}
