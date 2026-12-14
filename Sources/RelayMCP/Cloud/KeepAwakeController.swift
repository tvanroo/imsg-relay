import Foundation

#if canImport(IOKit)
  import IOKit
  #if canImport(IOKit.pwr_mgt)
    import IOKit.pwr_mgt
  #endif
  #if canImport(IOKit.ps)
    import IOKit.ps
  #endif
#endif

public enum KeepAwakeError: Error, Equatable, Sendable, LocalizedError {
  case assertionUnsupported
  case assertionCreateFailed(Int32)

  public var errorDescription: String? {
    switch self {
    case .assertionUnsupported:
      return "Power assertions are only supported on macOS with IOKit power management."
    case .assertionCreateFailed(let code):
      return "IOPMAssertionCreateWithName failed with IOReturn \(code)."
    }
  }
}

public protocol PowerAssertionProviding: Sendable {
  func isOnACPower() -> Bool
  func acquirePreventUserIdleSystemSleep(reason: String) throws -> UInt32
  func releaseAssertion(id: UInt32)
}

public struct SystemPowerAssertionProvider: PowerAssertionProviding {
  public init() {}

  public func isOnACPower() -> Bool {
    #if canImport(IOKit) && canImport(IOKit.ps)
      if IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() != nil {
        return true
      }
      if let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
        let sourceType = IOPSGetProvidingPowerSourceType(snapshot)?.takeRetainedValue() as String?
      {
        return sourceType == kIOPSACPowerValue
      }
      return false
    #else
      return false
    #endif
  }

  public func acquirePreventUserIdleSystemSleep(reason: String) throws -> UInt32 {
    #if canImport(IOKit) && canImport(IOKit.pwr_mgt)
      var assertionID: IOPMAssertionID = 0
      let status = IOPMAssertionCreateWithName(
        kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
        IOPMAssertionLevel(kIOPMAssertionLevelOn),
        reason as CFString,
        &assertionID
      )
      guard status == kIOReturnSuccess else {
        throw KeepAwakeError.assertionCreateFailed(status)
      }
      return assertionID
    #else
      throw KeepAwakeError.assertionUnsupported
    #endif
  }

  public func releaseAssertion(id: UInt32) {
    #if canImport(IOKit) && canImport(IOKit.pwr_mgt)
      _ = IOPMAssertionRelease(id)
    #endif
  }
}

public struct KeepAwakeState: Equatable, Sendable {
  public var optedIn: Bool
  public var onACPower: Bool
  public var isEntitled: Bool
  public var isTunnelConnected: Bool
  public var permissionsHealthy: Bool
  public var isSystemSleeping: Bool
  public var isTornDown: Bool
  public var isAssertionActive: Bool
  public var activeAssertionID: UInt32?
  public var lastErrorDescription: String?

  public var shouldHoldAssertion: Bool {
    optedIn
      && onACPower
      && isEntitled
      && isTunnelConnected
      && permissionsHealthy
      && !isSystemSleeping
      && !isTornDown
  }

  public init(
    optedIn: Bool = false,
    onACPower: Bool = false,
    isEntitled: Bool = false,
    isTunnelConnected: Bool = false,
    permissionsHealthy: Bool = false,
    isSystemSleeping: Bool = false,
    isTornDown: Bool = false,
    isAssertionActive: Bool = false,
    activeAssertionID: UInt32? = nil,
    lastErrorDescription: String? = nil
  ) {
    self.optedIn = optedIn
    self.onACPower = onACPower
    self.isEntitled = isEntitled
    self.isTunnelConnected = isTunnelConnected
    self.permissionsHealthy = permissionsHealthy
    self.isSystemSleeping = isSystemSleeping
    self.isTornDown = isTornDown
    self.isAssertionActive = isAssertionActive
    self.activeAssertionID = activeAssertionID
    self.lastErrorDescription = lastErrorDescription
  }
}

private final class ActiveAssertionSlot: @unchecked Sendable {
  private let lock = NSLock()
  private let provider: any PowerAssertionProviding
  private var assertionID: UInt32?

  init(provider: any PowerAssertionProviding) {
    self.provider = provider
  }

  deinit {
    releaseIfNeeded()
  }

  var currentID: UInt32? {
    lock.withLock { assertionID }
  }

  func setID(_ id: UInt32?) {
    lock.withLock { assertionID = id }
  }

  @discardableResult
  func releaseIfNeeded() -> UInt32? {
    let existing: UInt32? = lock.withLock {
      let current = assertionID
      assertionID = nil
      return current
    }
    if let existing {
      provider.releaseAssertion(id: existing)
    }
    return existing
  }
}

/// Manages `kIOPMAssertionTypePreventUserIdleSystemSleep` for Mac Relay Cloud Bridge.
/// Defaults OFF (`optedIn = false`) and acquires only when opted in, on AC power,
/// entitled, tunnel-connected, permissions-healthy, and awake.
@MainActor
public final class KeepAwakeController: Sendable {
  public static let defaultReason = "Mac Relay Cloud Bridge active on AC power"

  private let powerProvider: any PowerAssertionProviding
  private let assertionSlot: ActiveAssertionSlot
  private let reason: String

  public private(set) var state: KeepAwakeState

  public init(
    powerProvider: any PowerAssertionProviding = SystemPowerAssertionProvider(),
    optedIn: Bool = false,
    reason: String = KeepAwakeController.defaultReason
  ) {
    self.powerProvider = powerProvider
    self.assertionSlot = ActiveAssertionSlot(provider: powerProvider)
    self.reason = reason
    self.state = KeepAwakeState(
      optedIn: optedIn,
      onACPower: powerProvider.isOnACPower()
    )
    reconcile()
  }

  public var isAssertionActive: Bool {
    state.isAssertionActive
  }

  public func setOptedIn(_ optedIn: Bool) {
    state.optedIn = optedIn
    reconcile()
  }

  public func setOnACPower(_ onACPower: Bool) {
    state.onACPower = onACPower
    reconcile()
  }

  public func refreshPowerSource() {
    state.onACPower = powerProvider.isOnACPower()
    reconcile()
  }

  public func setEntitled(_ entitled: Bool) {
    state.isEntitled = entitled
    reconcile()
  }

  public func setTunnelConnected(_ connected: Bool) {
    state.isTunnelConnected = connected
    reconcile()
  }

  public func setPermissionsHealthy(_ healthy: Bool) {
    state.permissionsHealthy = healthy
    reconcile()
  }

  public func updateConditions(
    optedIn: Bool? = nil,
    onACPower: Bool? = nil,
    isEntitled: Bool? = nil,
    isTunnelConnected: Bool? = nil,
    permissionsHealthy: Bool? = nil
  ) {
    if let optedIn { state.optedIn = optedIn }
    if let onACPower { state.onACPower = onACPower }
    if let isEntitled { state.isEntitled = isEntitled }
    if let isTunnelConnected { state.isTunnelConnected = isTunnelConnected }
    if let permissionsHealthy { state.permissionsHealthy = permissionsHealthy }
    reconcile()
  }

  public func handleWillSleep() {
    state.isSystemSleeping = true
    reconcile()
  }

  public func handleDidWake() {
    state.isSystemSleeping = false
    state.onACPower = powerProvider.isOnACPower()
    reconcile()
  }

  public func handleError(_ description: String) {
    state.lastErrorDescription = description
    releaseAssertionIfActive()
  }

  public func teardown() {
    state.isTornDown = true
    releaseAssertionIfActive()
  }

  private func reconcile() {
    guard state.shouldHoldAssertion else {
      releaseAssertionIfActive()
      return
    }
    guard assertionSlot.currentID == nil else {
      state.isAssertionActive = true
      state.activeAssertionID = assertionSlot.currentID
      return
    }
    do {
      let id = try powerProvider.acquirePreventUserIdleSystemSleep(reason: reason)
      assertionSlot.setID(id)
      state.isAssertionActive = true
      state.activeAssertionID = id
      state.lastErrorDescription = nil
    } catch {
      releaseAssertionIfActive()
      state.lastErrorDescription = error.localizedDescription
    }
  }

  private func releaseAssertionIfActive() {
    assertionSlot.releaseIfNeeded()
    state.isAssertionActive = false
    state.activeAssertionID = nil
  }
}
