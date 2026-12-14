import Foundation
import Testing

@testable import RelayMCP

@Suite("Physical Mac KeepAwake C04 Drill")
struct PhysicalMacKeepAwakeTests {
  @Test("C04 pmset assertion lifecycle across 10 sleep/battery/revoke cycles")
  @MainActor
  func physicalPmsetAssertionLifecycle() throws {
    let provider = SystemPowerAssertionProvider()
    guard provider.isOnACPower() else {
      return
    }

    let reason = "Mac Relay C04 Verification \(UUID().uuidString)"
    var controller: KeepAwakeController? = KeepAwakeController(
      powerProvider: provider,
      optedIn: false,
      reason: reason
    )
    defer {
      controller?.teardown()
      controller = nil
    }

    #expect(controller?.isAssertionActive == false)
    #expect(try matchingAssertionCount(reason: reason) == 0)

    for cycle in 1...10 {
      controller?.setEntitled(true)
      controller?.setTunnelConnected(true)
      controller?.setPermissionsHealthy(true)
      controller?.setOnACPower(true)
      controller?.setOptedIn(true)
      #expect(controller?.isAssertionActive == true, "cycle \(cycle) active")
      #expect(try matchingAssertionCount(reason: reason) == 1, "cycle \(cycle) pmset == 1")

      switch cycle % 4 {
      case 1:
        controller?.setOnACPower(false)
        #expect(controller?.isAssertionActive == false)
        #expect(try matchingAssertionCount(reason: reason) == 0)
        controller?.setOnACPower(true)
      case 2:
        controller?.handleWillSleep()
        #expect(controller?.isAssertionActive == false)
        #expect(try matchingAssertionCount(reason: reason) == 0)
        controller?.handleDidWake()
      case 3:
        controller?.setEntitled(false)
        #expect(controller?.isAssertionActive == false)
        #expect(try matchingAssertionCount(reason: reason) == 0)
        controller?.setEntitled(true)
      default:
        controller?.setTunnelConnected(false)
        #expect(controller?.isAssertionActive == false)
        #expect(try matchingAssertionCount(reason: reason) == 0)
        controller?.setTunnelConnected(true)
      }

      #expect(controller?.isAssertionActive == true, "cycle \(cycle) restored")
      #expect(try matchingAssertionCount(reason: reason) == 1, "cycle \(cycle) restored == 1")

      controller?.setOptedIn(false)
      #expect(controller?.isAssertionActive == false, "cycle \(cycle) opt-out")
      #expect(try matchingAssertionCount(reason: reason) == 0, "cycle \(cycle) opt-out == 0")
    }

    controller?.setOptedIn(true)
    #expect(try matchingAssertionCount(reason: reason) == 1)
    controller?.teardown()
    controller = nil
    #expect(try matchingAssertionCount(reason: reason) == 0)
  }

  private func matchingAssertionCount(reason: String) throws -> Int {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
    process.arguments = ["-g", "assertions"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
      throw KeepAwakeError.assertionCreateFailed(process.terminationStatus)
    }
    let output = String(decoding: data, as: UTF8.self)
    return output.components(separatedBy: "\n").filter { line in
      line.contains("PreventUserIdleSystemSleep") && line.contains(reason)
    }.count
  }
}
