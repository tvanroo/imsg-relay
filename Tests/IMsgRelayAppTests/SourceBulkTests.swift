import Foundation
import RelayReadModel
import Testing

@testable import IMsgRelayApp

@Suite("Bulk permissions and local setup checks")
struct SourceBulkTests {
  @Test func unsupportedSourcesAreVisibleButNeverEnabledByBulkChanges() {
    #expect(SourceGroup.communication.sources.contains(.whatsapp))
    var policy = MCPPolicySnapshot.empty
    SourceBulkPolicy.setAll(true, remote: false, in: &policy)
    #expect(!policy.local.contains(.whatsapp))
    // A saved preference from another version may still exist. Do not mirror it.
    policy.local.insert(.whatsapp)
    SourceBulkPolicy.setAll(true, remote: true, in: &policy)
    #expect(!policy.remote.contains(.whatsapp))
    #expect(policy.local.contains(.whatsapp))
    #expect(SourceBulkPolicy(policy, remote: true).allEnabled)
    policy.remote.insert(.whatsapp)
    SourceBulkPolicy.setAll(true, remote: true, in: &policy)
    #expect(policy.remote.contains(.whatsapp))
    SourceBulkPolicy.setAll(false, remote: true, in: &policy)
    #expect(policy.remote.isEmpty && policy.local.contains(.whatsapp))
    SourceBulkPolicy.setAll(false, remote: false, in: &policy)
    #expect(policy.local.isEmpty)
  }

  @Test func unsupportedOnlySavedAccessCannotStartPairing() {
    var policy = MCPPolicySnapshot(local: [.whatsapp], remote: [.whatsapp])
    #expect(policy.supportedLocalSources.isEmpty)
    #expect(policy.supportedRemoteSources.isEmpty)
    #expect(SourceBulkPolicy(policy, remote: true).eligible.isEmpty)
    #expect(SourceBulkPolicy(policy, remote: true).enabled == [.whatsapp])
    policy.local.insert(.messages)
    #expect(policy.supportedRemoteSources.isEmpty)
    SourceBulkPolicy.setAll(true, remote: true, in: &policy)
    #expect(policy.supportedRemoteSources == [.messages])
    #expect(policy.remote == [.whatsapp, .messages])
    SourceBulkPolicy.setAll(false, remote: true, in: &policy)
    #expect(policy.remote.isEmpty)
  }

  @Test func cloudCanOnlyEnableEligibleSources() {
    var policy = MCPPolicySnapshot.empty
    #expect(!SourceBulkPolicy(policy, remote: true).allEnabled)
    SourceBulkPolicy.setAll(true, remote: true, in: &policy)
    #expect(policy == .empty)

    policy = MCPPolicySnapshot(
      local: [.photos, .mail, .safari, .books], remote: [.mail],
      localContentSources: [.mail, .safari], remoteContentSources: [.mail])
    #expect(!SourceBulkPolicy(policy, remote: true).allEnabled)
    SourceBulkPolicy.setAll(true, remote: true, in: &policy)
    #expect(SourceBulkPolicy(policy, remote: true).allEnabled)
    #expect(policy.remote == [.photos, .mail, .safari, .books])
    #expect(policy.remoteContentSources == [.mail])
    #expect(!policy.photoPreviewAllowed)
    let enabled = policy
    SourceBulkPolicy.setAll(true, remote: true, in: &policy)
    #expect(policy == enabled)
    SourceBulkPolicy.setAll(false, remote: true, in: &policy)
    #expect(policy.remote.isEmpty && policy.remoteContentSources.isEmpty)
    #expect(policy.local == enabled.local)
    #expect(policy.localContentSources == enabled.localContentSources)
  }

  @Test func localBulkPreservesExistingPreviewsUntilBothImageSourcesAreRemoved() {
    var policy = MCPPolicySnapshot(
      local: [.mail, .photos], remote: [.photos], photoPreviewAllowed: true,
      localContentSources: [.mail])
    SourceBulkPolicy.setAll(true, remote: false, in: &policy)
    #expect(SourceBulkPolicy(policy, remote: false).allEnabled)
    #expect(policy.local == Set(MCPSource.allCases).subtracting([.whatsapp]))
    #expect(policy.localContentSources == [.mail])
    #expect(policy.remote == [.photos])
    #expect(policy.remoteContentSources.isEmpty)
    #expect(policy.photoPreviewAllowed)
    SourceBulkPolicy.setAll(false, remote: true, in: &policy)
    #expect(policy.photoPreviewAllowed)
    SourceBulkPolicy.setAll(false, remote: false, in: &policy)
    #expect(policy.local.isEmpty && policy.remote.isEmpty)
    #expect(policy.localContentSources.isEmpty && policy.remoteContentSources.isEmpty)
    #expect(!policy.photoPreviewAllowed)
    SourceBulkPolicy.setAll(true, remote: false, in: &policy)
    #expect(!policy.photoPreviewAllowed)
    #expect(policy.localContentSources.isEmpty && policy.remote.isEmpty)
  }

  @Test func oneWriteNarrowsGrantsAndNeverRestoresThem() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("policy.json")
    let store = MCPPolicyStore(fileURL: file)
    let cloud = MCPAssistantIdentity.remote(deviceID: "fixture", grantID: "fixture")
    let local = MCPAssistantIdentity.local(token: UUID().uuidString)
    let selection = MCPResourceSelection(resourceIDs: ["local-box"], canReadContent: true)
    try store.update {
      $0.local = [.mail, .books, .contacts]
      $0.remote = $0.local
      $0.localContentSources = [.mail]
      $0.remoteContentSources = [.mail]
    }
    try store.setSelections([.mail: selection], for: cloud)
    let previous = try store.setSelections([.mail: selection], for: local)
    let disabled = try store.update { SourceBulkPolicy.setAll(false, remote: true, in: &$0) }
    #expect(disabled.policyVersion == previous.policyVersion + 1)
    #expect(disabled.selections(for: cloud).isEmpty)
    #expect(disabled.selections(for: local)[.mail] == selection)
    let restored = try store.update { SourceBulkPolicy.setAll(true, remote: true, in: &$0) }
    #expect(restored.policyVersion == previous.policyVersion + 2)
    #expect(restored.remoteContentSources.isEmpty)
    #expect(restored.selections(for: cloud).isEmpty)
    let off = try store.update { SourceBulkPolicy.setAll(false, remote: false, in: &$0) }
    #expect(off.policyVersion == previous.policyVersion + 3)
    #expect(off.selections(for: local).isEmpty)
    #expect(MCPPolicyStore(fileURL: file).snapshot() == off)
  }

  @MainActor
  @Test func checksAllLocalSourcesExactlyOnceAndNeverRequestsImmich() async {
    let checks = SourceBulkChecks()
    checks.start(Set(MCPSource.allCases))
    let expected = Set(MCPSource.allCases).subtracting([.immich])
    #expect(Set(checks.queue) == expected)
    #expect(checks.queue.count == expected.count)
    var visited: [MCPSource] = []
    var published: [MCPSource] = []
    await checks.run(checks.id!) { source in
      #expect(checks.active == source)
      visited.append(source)
      let status: TCCAuthorizationStatus = source == .contacts ? .denied : .authorized
      return SourceSetupObservation(
        status: status,
        result: SourceReadiness(status == .denied ? .permission : .ready, "Fixture"),
        photos: nil)
    } publish: { source, _ in
      published.append(source)
    }
    #expect(checks.results[.contacts]?.state == .permission)
    #expect(checks.results.count == expected.count)
    #expect(visited == checks.queue && published == checks.queue)
    #expect(checks.id == nil && checks.active == nil && !checks.cancelled)
    checks.start([.immich])
    #expect(checks.id == nil && checks.queue.isEmpty && checks.results.isEmpty)
  }

  @MainActor
  @Test func serverRequiresExplicitInclusionAndMustBeListed() {
    let checks = SourceBulkChecks()
    checks.start([.contacts, .immich])
    #expect(checks.queue == [.contacts])
    checks.start([.contacts, .immich], includeImmich: true)
    #expect(checks.queue == [.contacts, .immich])
    checks.start([.contacts], includeImmich: true)
    #expect(checks.queue == [.contacts])
  }

  @MainActor
  @Test func cancellationDiscardsLateResultAndPreservesCompletedChecks() async {
    let checks = SourceBulkChecks()
    checks.start([.messages, .contacts, .photos, .immich])
    let runID = checks.id!
    var visited: [MCPSource] = []
    var published: [MCPSource] = []
    await checks.run(runID) { source in
      visited.append(source)
      if visited.count == 2 { checks.cancel() }
      return SourceSetupObservation(
        status: .authorized, result: SourceReadiness(.ready, "Fixture"), photos: nil)
    } publish: { source, _ in
      published.append(source)
    }
    #expect(checks.cancelled && checks.id == nil)
    #expect(visited.count == 2 && published == [.messages])
    #expect(checks.results.count == 1)
    checks.start([.mail])
    await checks.run(runID) { _ in
      Issue.record("Should not restart a cancelled run")
      return nil
    } publish: { _, _ in
      Issue.record("Attempted to publish stale results")
    }
    #expect(checks.results.isEmpty && !checks.cancelled)
    #expect(checks.active == .mail)
    await checks.run(checks.id!) { _ in
      nil
    } publish: { _, _ in
      Issue.record("Unavailable settings must not change shared status")
    }
    #expect(checks.results[.mail]?.state == .unavailable)
  }
}
