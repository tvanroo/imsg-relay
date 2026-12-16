import Foundation
import RelayReadModel

extension HarnessInstallerService {
  func inspectStatus(data: Data, harness: HarnessID) -> (HarnessStatus, MCPAssistantIdentity?) {
    let command = environment.relayExecutableURL.path
    let args = ["mcp"]
    do {
      switch harness.configFormat {
      case .toml:
        let text = try decodeUTF8(data)
        let inspection = try tomlEditor.inspect(text, expectedCommand: command, expectedArgs: args)
        if inspection.hasConflict {
          return (
            .conflict(
              inspection.conflictReason ?? "Conflicting [mcp_servers.mac-relay] entry."), nil
          )
        }
        return (
          inspection.isConfigured ? .configured : .availableNotConfigured,
          inspection.assistantIdentity
        )
      case .json:
        let inspection = try jsonEditor.inspect(
          data: data,
          layout: JSONHarnessLayout(harness: harness),
          expectedCommand: command,
          expectedArgs: args
        )
        if let remoteReason = inspection.remoteGatewayReason {
          return (.unsupportedRemote(remoteReason), nil)
        }
        if inspection.hasConflict {
          return (.conflict(inspection.conflictReason ?? "Conflicting mac-relay entry."), nil)
        }
        return (
          inspection.isConfigured ? .configured : .availableNotConfigured,
          inspection.assistantIdentity
        )
      }
    } catch {
      return (.error(error.localizedDescription), nil)
    }
  }

  func readExistingWrapped(at url: URL) throws -> LockedConfigReadResult {
    do {
      return try writer.readExisting(at: url, boundaryRoot: environment.homeDirectory)
    } catch let error as AtomicConfigWriterError {
      throw HarnessInstallerError.atomicWrite(error)
    }
  }

  func decodeUTF8(_ data: Data?) throws -> String {
    guard let data else { return "" }
    guard let string = String(data: data, encoding: .utf8) else {
      throw HarnessInstallerError.malformedConfiguration("Configuration file is not valid UTF-8.")
    }
    return string
  }

  func writeValidatedAtomically(
    _ data: Data,
    to targetPath: URL,
    format: HarnessConfigFormat,
    expectedPreimage: Data?,
    ownerOnly: Bool = false
  ) throws {
    do {
      try writer.writeAtomically(
        data,
        to: targetPath,
        boundaryRoot: environment.homeDirectory,
        expectedPreimageSHA256: expectedPreimage,
        defaultMode: 0o600,
        ownerOnly: ownerOnly
      ) { tempURL in
        let writtenData = try Data(contentsOf: tempURL)
        switch format {
        case .json:
          try jsonEditor.validateJSONData(writtenData)
        case .toml:
          guard let text = String(data: writtenData, encoding: .utf8) else {
            throw HarnessInstallerError.malformedConfiguration("Written TOML is not valid UTF-8.")
          }
          try tomlEditor.validateSyntax(text)
        }
      }
    } catch let error as AtomicConfigWriterError {
      throw HarnessInstallerError.atomicWrite(error)
    }
  }

  func computeInstallEdit(
    harness: HarnessID,
    targetPath: URL,
    existingData: Data?,
    command: String,
    launcher: HarnessLauncher,
    replaceConflicting: Bool
  ) throws -> (plan: HarnessInstallPlan, updatedData: Data, previousEntry: String?) {
    do {
      switch harness.configFormat {
      case .toml:
        let text = try decodeUTF8(existingData)
        let edit = try tomlEditor.applyInstall(
          to: text,
          command: command,
          args: launcher.args,
          replaceExisting: replaceConflicting,
          assistantToken: launcher.token
        )
        let plan = HarnessInstallPlan(
          harness: harness,
          targetPath: targetPath,
          redactedDiff: edit.redactedDiff,
          willModify: edit.changed,
          conflictReason: nil
        )
        return (plan, Data(edit.updatedContent.utf8), edit.previousEntryTOML)
      case .json:
        let edit = try jsonEditor.applyInstall(
          data: existingData,
          layout: JSONHarnessLayout(harness: harness),
          command: command,
          args: launcher.args,
          replaceExisting: replaceConflicting,
          assistantToken: launcher.token
        )
        let plan = HarnessInstallPlan(
          harness: harness,
          targetPath: targetPath,
          redactedDiff: edit.redactedDiff,
          willModify: edit.changed,
          conflictReason: nil
        )
        return (plan, edit.updatedData, edit.previousEntryJSON)
      }
    } catch let error as TOMLEditorError {
      throw HarnessInstallerError.malformedConfiguration(error.localizedDescription)
    }
  }

  func undoViaCLIIfApplicable(
    receipt: HarnessInstallReceipt,
    preferCLI: Bool
  ) async throws -> HarnessUndoOutcome? {
    guard preferCLI,
      receipt.harness == .claudeCode,
      receipt.previousEntryJSONOrTOML == nil,
      let cliURL = environment.resolveCLIExecutable(for: .claudeCode)
    else {
      return nil
    }
    let removeRes = try await processRunner.run(
      executableURL: cliURL,
      arguments: ["mcp", "remove", "--scope", "user", JSONConfigEditor.managedServerKey],
      environment: nil,
      stdinData: nil
    )
    guard removeRes.exitCode == 0 else {
      throw HarnessInstallerError.cliExecutionFailed(
        command: "claude mcp remove",
        exitCode: removeRes.exitCode,
        stderr: "Removal failed."
      )
    }
    return HarnessUndoOutcome(
      harness: receipt.harness,
      targetPath: receipt.targetPath,
      modified: true,
      usedCLI: true,
      restoredPreviousEntry: false
    )
  }

  func computeUndoEdit(
    receipt: HarnessInstallReceipt,
    existingData: Data?,
    command: String,
    args: [String]
  ) throws -> (changed: Bool, restored: Bool, updatedData: Data) {
    do {
      switch receipt.harness.configFormat {
      case .toml:
        guard let rawData = existingData else {
          return (false, false, Data())
        }
        let text = try decodeUTF8(rawData)
        let edit = try tomlEditor.applyUndo(
          to: text,
          command: command,
          args: args,
          previousBlock: receipt.previousEntryJSONOrTOML
        )
        return (edit.changed, edit.restoredPreviousEntry, Data(edit.updatedContent.utf8))
      case .json:
        let edit = try jsonEditor.applyUndo(
          data: existingData,
          layout: JSONHarnessLayout(harness: receipt.harness),
          command: command,
          args: args,
          previousEntryJSON: receipt.previousEntryJSONOrTOML
        )
        return (edit.changed, edit.restoredPreviousEntry, edit.updatedData)
      }
    } catch let error as TOMLEditorError {
      throw HarnessInstallerError.malformedConfiguration(error.localizedDescription)
    }
  }

  func attemptCLIDirectInstall(
    harness: HarnessID,
    command: String,
    args: [String],
    targetPath: URL,
    plan: HarnessInstallPlan
  ) async throws -> HarnessInstallOutcome? {
    guard let cliURL = environment.resolveCLIExecutable(for: harness) else {
      return nil
    }

    switch harness {
    case .claudeCode:
      let addArgs =
        [
          "mcp", "add", "--scope", "user", "--transport", "stdio",
          JSONConfigEditor.managedServerKey, "--", command,
        ] + args
      let addResult = try await processRunner.run(
        executableURL: cliURL, arguments: addArgs, environment: nil, stdinData: nil)
      guard addResult.exitCode == 0 else {
        throw HarnessInstallerError.cliExecutionFailed(
          command: "claude mcp add",
          exitCode: addResult.exitCode,
          stderr: "Installation failed."
        )
      }
      let listResult = try await processRunner.run(
        executableURL: cliURL,
        arguments: ["mcp", "list"],
        environment: nil,
        stdinData: nil
      )
      let receipt = HarnessInstallReceipt(
        harness: harness, targetPath: targetPath, previousEntryJSONOrTOML: nil)
      return HarnessInstallOutcome(
        plan: plan, receipt: receipt, usedCLI: true,
        cliProbeSummary: listResult.exitCode == 0 ? "Registration check completed." : nil)

    case .openClaw:
      let addArgs =
        ["mcp", "add", JSONConfigEditor.managedServerKey, "--command", command, "--args"] + args
      let addResult = try await processRunner.run(
        executableURL: cliURL, arguments: addArgs, environment: nil, stdinData: nil)
      guard addResult.exitCode == 0 else {
        throw HarnessInstallerError.cliExecutionFailed(
          command: "openclaw mcp add",
          exitCode: addResult.exitCode,
          stderr: "Installation failed."
        )
      }
      let doctorResult = try await processRunner.run(
        executableURL: cliURL,
        arguments: ["doctor"],
        environment: nil,
        stdinData: nil
      )
      let receipt = HarnessInstallReceipt(
        harness: harness, targetPath: targetPath, previousEntryJSONOrTOML: nil)
      return HarnessInstallOutcome(
        plan: plan, receipt: receipt, usedCLI: true,
        cliProbeSummary: doctorResult.exitCode == 0 ? "Registration check completed." : nil)

    case .codexCLI, .antigravity, .claudeDesktop, .cursor, .geminiCLI, .windsurf, .vsCodeCopilot:
      return nil
    }
  }
}
