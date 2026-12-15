import Darwin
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

  @Test("C04 SIGTERM and SIGKILL against IMsgRelayApp release pmset assertions with zero leaks")
  func terminateSignalsReleaseAssertions() throws {
    let provider = SystemPowerAssertionProvider()
    guard provider.isOnACPower(), let appBinaryURL = locateIMsgRelayAppBinary() else {
      return
    }

    for useSIGKILL in [false, true] {
      let reason = "Mac Relay C04 \(useSIGKILL ? "SIGKILL" : "SIGTERM") \(UUID().uuidString)"
      let proc = Process()
      proc.executableURL = appBinaryURL
      var env = ProcessInfo.processInfo.environment
      env["MACRELAY_C04_HOLD_ASSERTION"] = reason
      proc.environment = env
      let outPipe = Pipe()
      proc.standardOutput = outPipe
      proc.standardError = Pipe()
      try proc.run()
      defer {
        if proc.isRunning {
          kill(proc.processIdentifier, SIGKILL)
          proc.waitUntilExit()
        }
      }

      let ready = waitForAssertionReady(pipe: outPipe, process: proc)
      #expect(ready)
      #expect(try matchingAssertionCount(reason: reason) == 1)

      if useSIGKILL {
        kill(proc.processIdentifier, SIGKILL)
      } else {
        proc.terminate()
      }
      proc.waitUntilExit()
      try waitUntilZeroAssertions(reason: reason)
      #expect(try matchingAssertionCount(reason: reason) == 0)
    }
  }

  private func locateIMsgRelayAppBinary() -> URL? {
    let testExec = URL(fileURLWithPath: CommandLine.arguments[0])
    var dir = testExec.deletingLastPathComponent()
    for _ in 0..<5 {
      let candidate = dir.appendingPathComponent("IMsgRelayApp")
      if FileManager.default.isExecutableFile(atPath: candidate.path) {
        return candidate
      }
      dir = dir.deletingLastPathComponent()
    }
    return nil
  }

  private func waitForAssertionReady(pipe: Pipe, process: Process) -> Bool {
    let deadline = Date().addingTimeInterval(5)
    var buffer = Data()
    while Date() < deadline {
      let chunk = pipe.fileHandleForReading.availableData
      if !chunk.isEmpty {
        buffer.append(chunk)
        let text = String(decoding: buffer, as: UTF8.self)
        if text.contains("ASSERTION_READY") {
          return true
        }
        if text.contains("ASSERTION_INACTIVE") {
          return false
        }
      }
      if !process.isRunning {
        return false
      }
      Thread.sleep(forTimeInterval: 0.05)
    }
    return false
  }

  private func waitUntilZeroAssertions(reason: String) throws {
    let deadline = Date().addingTimeInterval(3)
    while Date() < deadline {
      if try matchingAssertionCount(reason: reason) == 0 {
        return
      }
      Thread.sleep(forTimeInterval: 0.05)
    }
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
