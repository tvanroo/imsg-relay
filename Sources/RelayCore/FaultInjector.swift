import Foundation

public enum SimulatedFaultError: Error, LocalizedError, Sendable, Equatable {
  case beforePublish(intentID: String)
  case afterPublishBeforeCommit(intentID: String)
  case disconnectedMidCopy(filename: String)
  case destinationOffline(destinationID: String)
  case diskFull(availableBytes: Int64, requiredFloorBytes: Int64)
  case photosAccessDenied

  public var errorDescription: String? {
    switch self {
    case .beforePublish(let intentID):
      return "Simulated crash before publish for intent \(intentID)"
    case .afterPublishBeforeCommit(let intentID):
      return "Simulated crash after publish (before DB commit) for intent \(intentID)"
    case .disconnectedMidCopy(let filename):
      return "Simulated SMB disconnect mid-copy on \(filename)"
    case .destinationOffline(let destinationID):
      return "Simulated destination offline (\(destinationID))"
    case .diskFull(let avail, let req):
      return "Simulated staging disk full (available=\(avail), requiredFloor=\(req))"
    case .photosAccessDenied:
      return "Simulated Photos access denied"
    }
  }
}

/// Deterministic fault injection hooks for Pass 2 failure drills and automated tests.
public actor FaultInjector {
  public var failSMBMidCopyCount: Int
  public var crashBeforePublish: Bool
  public var crashAfterPublishBeforeCommit: Bool
  public var simulateDiskFull: Bool
  public var simulatePhotosAccessDenied: Bool
  public var simulateSMBOffline: Bool
  public var cloudOnlyAssetIDs: Set<String>

  public init(
    failSMBMidCopyCount: Int = 0,
    crashBeforePublish: Bool = false,
    crashAfterPublishBeforeCommit: Bool = false,
    simulateDiskFull: Bool = false,
    simulatePhotosAccessDenied: Bool = false,
    simulateSMBOffline: Bool = false,
    cloudOnlyAssetIDs: Set<String> = []
  ) {
    self.failSMBMidCopyCount = failSMBMidCopyCount
    self.crashBeforePublish = crashBeforePublish
    self.crashAfterPublishBeforeCommit = crashAfterPublishBeforeCommit
    self.simulateDiskFull = simulateDiskFull
    self.simulatePhotosAccessDenied = simulatePhotosAccessDenied
    self.simulateSMBOffline = simulateSMBOffline
    self.cloudOnlyAssetIDs = cloudOnlyAssetIDs
  }

  public func setFailSMBMidCopyCount(_ count: Int) {
    failSMBMidCopyCount = count
  }

  public func setCrashBeforePublish(_ enabled: Bool) {
    crashBeforePublish = enabled
  }

  public func setCrashAfterPublishBeforeCommit(_ enabled: Bool) {
    crashAfterPublishBeforeCommit = enabled
  }

  public func setSimulateDiskFull(_ enabled: Bool) {
    simulateDiskFull = enabled
  }

  public func setSimulatePhotosAccessDenied(_ enabled: Bool) {
    simulatePhotosAccessDenied = enabled
  }

  public func setSimulateSMBOffline(_ enabled: Bool) {
    simulateSMBOffline = enabled
  }

  public func setCloudOnlyAssetIDs(_ ids: Set<String>) {
    cloudOnlyAssetIDs = ids
  }

  public func consumeSMBMidCopyFailure() -> Bool {
    guard failSMBMidCopyCount > 0 else { return false }
    failSMBMidCopyCount -= 1
    return true
  }

  public func consumeCrashBeforePublish() -> Bool {
    guard crashBeforePublish else { return false }
    crashBeforePublish = false
    return true
  }

  public func consumeCrashAfterPublishBeforeCommit() -> Bool {
    guard crashAfterPublishBeforeCommit else { return false }
    crashAfterPublishBeforeCommit = false
    return true
  }

  public func isCloudOnly(assetID: String) -> Bool {
    cloudOnlyAssetIDs.contains(assetID)
  }
}
