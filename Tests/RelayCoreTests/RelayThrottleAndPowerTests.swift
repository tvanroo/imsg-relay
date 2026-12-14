import Foundation
import Testing

@testable import RelayCore

@Suite("Relay Throttle, Power Guardrails & Unified State Tests")
struct RelayThrottleAndPowerTests {
  @Test("MultiRelayConfig decodes legacy JSON safely when throttle field is omitted")
  func backwardCompatibleThrottleDecoding() throws {
    let legacyJSON = Data(
      """
      {
        "schemaVersion": 2,
        "messagesGmailEnabled": true
      }
      """.utf8)
    let cfg = try JSONDecoder().decode(MultiRelayConfig.self, from: legacyJSON)
    #expect(cfg.throttle.maxItemsPerMinute == 0)
    #expect(cfg.throttle.maxUploadMBPerSecond == 0)
    #expect(cfg.throttle.pauseOnBatteryPower == false)
    #expect(cfg.throttle.pauseInLowPowerMode == false)
    #expect(cfg.throttle.quietHoursEnabled == false)
    #expect(cfg.throttle.maxRetryAttempts == 5)
  }

  @Test("SystemPowerMonitor handles same-day, midnight-wrapping, and equal quiet hours")
  func quietHoursEvaluation() {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 0)!

    func dateAt(hour: Int) -> Date {
      cal.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: hour, minute: 30))!
    }

    // Midnight wrap: 22:00 -> 07:00
    #expect(
      SystemPowerMonitor.isWithinQuietHours(
        startHour: 22, endHour: 7, date: dateAt(hour: 23), calendar: cal) == true)
    #expect(
      SystemPowerMonitor.isWithinQuietHours(
        startHour: 22, endHour: 7, date: dateAt(hour: 3), calendar: cal) == true)
    #expect(
      SystemPowerMonitor.isWithinQuietHours(
        startHour: 22, endHour: 7, date: dateAt(hour: 7), calendar: cal) == false)
    #expect(
      SystemPowerMonitor.isWithinQuietHours(
        startHour: 22, endHour: 7, date: dateAt(hour: 14), calendar: cal) == false)

    // Same-day window: 09:00 -> 17:00
    #expect(
      SystemPowerMonitor.isWithinQuietHours(
        startHour: 9, endHour: 17, date: dateAt(hour: 12), calendar: cal) == true)
    #expect(
      SystemPowerMonitor.isWithinQuietHours(
        startHour: 9, endHour: 17, date: dateAt(hour: 20), calendar: cal) == false)

    // Disabled / zero-width when start == end
    #expect(
      SystemPowerMonitor.isWithinQuietHours(
        startHour: 10, endHour: 10, date: dateAt(hour: 10), calendar: cal) == false)
  }

  @Test("SystemPowerMonitor selects pausedPower and pausedSchedule deterministically")
  func activePauseStateSelection() {
    let cal = Calendar.current
    let currentHour = cal.component(.hour, from: Date())
    let nextHour = (currentHour + 2) % 24

    let batteryCfg = RelayThrottleConfig(pauseOnBatteryPower: true)
    #expect(
      SystemPowerMonitor.activePauseState(
        for: batteryCfg, isOnBatteryOverride: true, isLowPowerOverride: false) == .pausedPower)
    #expect(
      SystemPowerMonitor.activePauseState(
        for: batteryCfg, isOnBatteryOverride: false, isLowPowerOverride: false) == nil)

    let lowPowerCfg = RelayThrottleConfig(pauseInLowPowerMode: true)
    #expect(
      SystemPowerMonitor.activePauseState(
        for: lowPowerCfg, isOnBatteryOverride: false, isLowPowerOverride: true) == .pausedPower)

    let quietCfg = RelayThrottleConfig(
      quietHoursEnabled: true,
      quietHoursStartHour: currentHour,
      quietHoursEndHour: nextHour
    )
    #expect(
      SystemPowerMonitor.activePauseState(
        for: quietCfg, isOnBatteryOverride: false, isLowPowerOverride: false) == .pausedSchedule)
  }

  @Test("RelayRateLimiter computes item/min delay, bandwidth delay, and bounded backoff")
  func rateLimiterDelayAndBackoff() async {
    let limiter = RelayRateLimiter()

    // 30 items/min => 2.0s minimum spacing; bandwidth 1 MB/s on 2 MB transfer => 2.0s
    let bwCfg = RelayThrottleConfig(maxItemsPerMinute: 0, maxUploadMBPerSecond: 1.0)
    let delay = await limiter.computeRequiredDelay(
      config: bwCfg,
      bytesTransferred: 2 * 1_048_576,
      now: Date()
    )
    #expect(delay >= 1.9 && delay <= 2.1)

    // Exponential backoff caps cleanly
    #expect(RelayRateLimiter.backoffDelay(attempt: 0, baseDelaySeconds: 2.0) == 2.0)
    #expect(RelayRateLimiter.backoffDelay(attempt: 2, baseDelaySeconds: 2.0) == 8.0)
    #expect(
      RelayRateLimiter.backoffDelay(attempt: 10, baseDelaySeconds: 2.0, maxDelaySeconds: 120.0)
        == 120.0)
  }

  @Test("PipelineState labels, health classification, and PipelineHealthSnapshot progress fields")
  func pipelineStateAndSnapshotMetadata() {
    #expect(PipelineState.syncing.displayLabel == "Syncing")
    #expect(PipelineState.syncing.isHealthy == true)
    #expect(PipelineState.pausedPower.displayLabel == "Paused (Battery)")
    #expect(PipelineState.pausedPower.isHealthy == true)
    #expect(PipelineState.pausedSchedule.displayLabel == "Quiet Hours")
    #expect(PipelineState.pausedRateLimit.displayLabel == "Cooling Down")
    #expect(PipelineState.destinationOffline.isHealthy == false)

    let snap = PipelineHealthSnapshot(
      id: "photos_archive",
      kind: .photosArchive,
      displayName: "Apple Photos -> Archive",
      state: .syncing,
      pendingCount: 10,
      activeOperation: "Batch 1",
      processedCount: 40,
      totalCount: 50,
      itemsPerMinute: 24.5,
      bytesPerSecond: 5_242_880,
      estimatedSecondsRemaining: 25,
      destinationSummary: "Immich Server"
    )
    #expect(snap.processedCount == 40)
    #expect(snap.totalCount == 50)
    #expect(snap.itemsPerMinute == 24.5)
    #expect(snap.destinationSummary == "Immich Server")
  }
}
