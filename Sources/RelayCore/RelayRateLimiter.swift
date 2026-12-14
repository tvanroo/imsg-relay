import Foundation

#if os(macOS)
  import IOKit.ps
#endif

public struct SystemPowerMonitor: Sendable {
  public static func isOnBatteryPower() -> Bool {
    #if os(macOS)
      guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
        let sourceType = IOPSGetProvidingPowerSourceType(snapshot)?.takeRetainedValue() as String?
      else {
        return false
      }
      return sourceType == kIOPSBatteryPowerValue
    #else
      return false
    #endif
  }

  public static func isLowPowerModeEnabled() -> Bool {
    #if os(macOS)
      return ProcessInfo.processInfo.isLowPowerModeEnabled
    #else
      return false
    #endif
  }

  public static func isWithinQuietHours(
    startHour: Int,
    endHour: Int,
    date: Date = Date(),
    calendar: Calendar = .current
  ) -> Bool {
    let start = ((startHour % 24) + 24) % 24
    let end = ((endHour % 24) + 24) % 24
    guard start != end else { return false }

    let hour = calendar.component(.hour, from: date)
    if start < end {
      return hour >= start && hour < end
    } else {
      // Wraps midnight, e.g., 22 -> 7 means [22..23] and [0..6]
      return hour >= start || hour < end
    }
  }

  public static func activePauseState(
    for config: RelayThrottleConfig,
    now: Date = Date(),
    isOnBatteryOverride: Bool? = nil,
    isLowPowerOverride: Bool? = nil
  ) -> PipelineState? {
    if config.pauseOnBatteryPower && (isOnBatteryOverride ?? isOnBatteryPower()) {
      return .pausedPower
    }
    if config.pauseInLowPowerMode && (isLowPowerOverride ?? isLowPowerModeEnabled()) {
      return .pausedPower
    }
    if config.quietHoursEnabled
      && isWithinQuietHours(
        startHour: config.quietHoursStartHour,
        endHour: config.quietHoursEndHour,
        date: now
      )
    {
      return .pausedSchedule
    }
    return nil
  }
}

public actor RelayRateLimiter {
  private var lastItemDispatchedAt: Date?
  private var bandwidthWindowEndsAt: Date?

  public init() {}

  public func computeRequiredDelay(
    config: RelayThrottleConfig,
    bytesTransferred: Int64,
    now: Date = Date()
  ) -> TimeInterval {
    var requiredDelay: TimeInterval = 0

    if config.maxItemsPerMinute > 0, let prev = lastItemDispatchedAt {
      let minInterval = 60.0 / Double(config.maxItemsPerMinute)
      let elapsed = now.timeIntervalSince(prev)
      if elapsed < minInterval {
        requiredDelay = max(requiredDelay, minInterval - elapsed)
      }
    }

    if config.maxUploadMBPerSecond > 0 && bytesTransferred > 0 {
      let bytesPerSec = config.maxUploadMBPerSecond * 1_048_576.0
      let byteDelay = Double(bytesTransferred) / bytesPerSec
      if let windowEnd = bandwidthWindowEndsAt, windowEnd > now {
        requiredDelay = max(requiredDelay, windowEnd.timeIntervalSince(now) + byteDelay)
      } else {
        requiredDelay = max(requiredDelay, byteDelay)
      }
    }

    return max(0, requiredDelay)
  }

  public func paceItem(config: RelayThrottleConfig, bytesTransferred: Int64) async throws {
    let now = Date()
    let delay = computeRequiredDelay(config: config, bytesTransferred: bytesTransferred, now: now)
    if config.maxUploadMBPerSecond > 0 && bytesTransferred > 0 {
      let bytesPerSec = config.maxUploadMBPerSecond * 1_048_576.0
      let duration = Double(bytesTransferred) / bytesPerSec
      let base = max(now, bandwidthWindowEndsAt ?? now)
      bandwidthWindowEndsAt = base.addingTimeInterval(duration)
    }
    lastItemDispatchedAt = now.addingTimeInterval(delay)

    if delay > 0.005 {
      let nanos = UInt64(delay * 1_000_000_000.0)
      try await Task.sleep(nanoseconds: nanos)
    }
  }

  public func paceBatchCooldown(config: RelayThrottleConfig) async throws {
    guard config.batchCooldownSeconds > 0 else { return }
    let nanos = UInt64(config.batchCooldownSeconds * 1_000_000_000.0)
    try await Task.sleep(nanoseconds: nanos)
  }

  public static func backoffDelay(
    attempt: Int,
    baseDelaySeconds: Double,
    maxDelaySeconds: Double = 120.0
  ) -> TimeInterval {
    let exp = pow(2.0, Double(max(0, attempt)))
    return min(maxDelaySeconds, max(0.25, baseDelaySeconds * exp))
  }
}
