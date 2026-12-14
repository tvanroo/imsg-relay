import Foundation
import Testing

@testable import RelayMCP

private struct OnboardingTempFixture {
  let root: URL
  let legacyConfigURL: URL
  let multiConfigURL: URL
  let completionMarkerURL: URL
  let receiptsURL: URL

  init() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("mac-relay-app-logic-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    self.root = root
    self.legacyConfigURL = root.appendingPathComponent("legacy-config.json")
    self.multiConfigURL = root.appendingPathComponent("multi-config.json")
    self.completionMarkerURL = root.appendingPathComponent("app-support/onboarding-complete")
    self.receiptsURL = root.appendingPathComponent("app-support/harness-receipts.json")
  }

  func cleanup() {
    try? FileManager.default.removeItem(at: root)
  }

  func touch(_ url: URL, contents: String = "{}") throws {
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(),
      withIntermediateDirectories: true
    )
    try Data(contents.utf8).write(to: url, options: .atomic)
  }
}

@Suite("HarnessReceiptStore & OnboardingEligibility")
struct AppLogicAndOnboardingTests {
  @Test("HarnessReceiptStore loads empty map when missing and persists/removes per harness")
  func receiptStorePersistenceAndRemoval() throws {
    let fixture = try OnboardingTempFixture()
    defer { fixture.cleanup() }

    let store = HarnessReceiptStore(fileURL: fixture.receiptsURL)
    #expect(try store.loadAll().isEmpty)
    #expect(try store.receipt(for: .claudeDesktop) == nil)

    let firstDate = Date(timeIntervalSince1970: 1_760_000_100)
    let secondDate = Date(timeIntervalSince1970: 1_760_000_200)
    let claudeReceipt = HarnessInstallReceipt(
      harness: .claudeDesktop,
      targetPath: fixture.root.appendingPathComponent("claude_desktop_config.json"),
      previousEntryJSONOrTOML: #"{"command":"/usr/local/bin/old"}"#,
      installedAt: firstDate
    )
    let codexReceipt = HarnessInstallReceipt(
      harness: .codexCLI,
      targetPath: fixture.root.appendingPathComponent("config.toml"),
      previousEntryJSONOrTOML: nil,
      installedAt: secondDate
    )

    try store.save(claudeReceipt)
    try store.save(codexReceipt)

    let loadedAll = try store.loadAll()
    #expect(loadedAll.count == 2)
    #expect(loadedAll[.claudeDesktop] == claudeReceipt)
    #expect(loadedAll[.codexCLI] == codexReceipt)
    #expect(try store.receipt(for: .claudeDesktop) == claudeReceipt)

    try store.remove(for: .claudeDesktop)
    let afterRemove = try store.loadAll()
    #expect(afterRemove.count == 1)
    #expect(afterRemove[.claudeDesktop] == nil)
    #expect(afterRemove[.codexCLI] == codexReceipt)

    // Removing an already-absent harness is a safe no-op.
    try store.remove(for: .claudeDesktop)
    #expect(try store.loadAll().count == 1)
  }

  @Test("OnboardingEligibility shows wizard only on clean first run")
  func onboardingCleanFirstRun() throws {
    let fixture = try OnboardingTempFixture()
    defer { fixture.cleanup() }

    let eligible = OnboardingEligibility.shouldShowOnboarding(
      legacyConfigURL: fixture.legacyConfigURL,
      multiConfigURL: fixture.multiConfigURL,
      completionMarkerURL: fixture.completionMarkerURL
    )
    #expect(eligible)
    #expect(
      OnboardingEligibility.shouldShowWizard(
        legacyConfigURL: fixture.legacyConfigURL,
        multiConfigURL: fixture.multiConfigURL,
        completionMarkerURL: fixture.completionMarkerURL
      )
    )
  }

  @Test("OnboardingEligibility returns false when legacy config exists")
  func onboardingSkippedWhenLegacyConfigExists() throws {
    let fixture = try OnboardingTempFixture()
    defer { fixture.cleanup() }

    try fixture.touch(fixture.legacyConfigURL)
    let eligible = OnboardingEligibility.shouldShowOnboarding(
      legacyConfigURL: fixture.legacyConfigURL,
      multiConfigURL: fixture.multiConfigURL,
      completionMarkerURL: fixture.completionMarkerURL
    )
    #expect(!eligible)
  }

  @Test("OnboardingEligibility returns false when multiConfig exists")
  func onboardingSkippedWhenMultiConfigExists() throws {
    let fixture = try OnboardingTempFixture()
    defer { fixture.cleanup() }

    try fixture.touch(fixture.multiConfigURL)
    let eligible = OnboardingEligibility.shouldShowOnboarding(
      legacyConfigURL: fixture.legacyConfigURL,
      multiConfigURL: fixture.multiConfigURL,
      completionMarkerURL: fixture.completionMarkerURL
    )
    #expect(!eligible)
  }

  @Test("OnboardingEligibility returns false when marker exists and markCompleted is idempotent")
  func onboardingMarkerAndIdempotency() throws {
    let fixture = try OnboardingTempFixture()
    defer { fixture.cleanup() }

    try OnboardingEligibility.markCompleted(at: fixture.completionMarkerURL)
    #expect(FileManager.default.fileExists(atPath: fixture.completionMarkerURL.path))
    #expect(
      !OnboardingEligibility.shouldShowOnboarding(
        legacyConfigURL: fixture.legacyConfigURL,
        multiConfigURL: fixture.multiConfigURL,
        completionMarkerURL: fixture.completionMarkerURL
      )
    )

    // Calling markCompleted again succeeds idempotently.
    try OnboardingEligibility.markCompleted(at: fixture.completionMarkerURL)
    #expect(
      !OnboardingEligibility.shouldShowOnboarding(
        legacyConfigURL: fixture.legacyConfigURL,
        multiConfigURL: fixture.multiConfigURL,
        completionMarkerURL: fixture.completionMarkerURL
      )
    )
  }
}
