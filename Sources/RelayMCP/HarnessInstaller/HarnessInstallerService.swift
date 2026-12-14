import Foundation

public struct HarnessInstallerService: Sendable {
  public let environment: HarnessEnvironment
  let processRunner: any ProcessRunning
  let writer: AtomicConfigWriter
  let jsonEditor = JSONConfigEditor()
  let tomlEditor = TOMLConfigEditor()
  private let probe = HarnessProbe()

  public init(
    environment: HarnessEnvironment = HarnessEnvironment(),
    processRunner: any ProcessRunning = FoundationProcessRunner(),
    fileInspector: any FileMetadataInspecting = POSIXFileMetadataInspector()
  ) {
    self.environment = environment
    self.processRunner = processRunner
    self.writer = AtomicConfigWriter(
      inspector: fileInspector,
      allowForeignOwnership: environment.allowForeignOwnershipForTesting
    )
  }

  public func currentPreimageSHA256(for harness: HarnessID) throws -> Data? {
    let targetPath = try environment.resolveTargetPath(for: harness)
    do {
      return try writer.readExisting(at: targetPath, boundaryRoot: environment.homeDirectory).sha256
    } catch let error as AtomicConfigWriterError {
      throw HarnessInstallerError.atomicWrite(error)
    }
  }

  public func detectAll() async -> [HarnessDetectionResult] {
    var results: [HarnessDetectionResult] = []
    for harness in HarnessID.allCases {
      results.append(await detectStatus(for: harness))
    }
    return results
  }

  public func detectStatus(for harness: HarnessID) async -> HarnessDetectionResult {
    let cliAvailable = environment.resolveCLIExecutable(for: harness) != nil
    let appInstalled = environment.isAppInstalled(for: harness)
    let targetPath: URL
    do {
      targetPath = try environment.resolveTargetPath(for: harness)
    } catch {
      let fallback = environment.homeDirectory.appendingPathComponent(
        harness.candidateConfigRelativePath)
      return HarnessDetectionResult(
        harness: harness,
        status: .error(error.localizedDescription),
        targetPath: fallback,
        cliAvailable: cliAvailable,
        appInstalled: appInstalled
      )
    }

    let existing: LockedConfigReadResult
    do {
      existing = try writer.readExisting(at: targetPath, boundaryRoot: environment.homeDirectory)
    } catch {
      return HarnessDetectionResult(
        harness: harness,
        status: .error(error.localizedDescription),
        targetPath: targetPath,
        cliAvailable: cliAvailable,
        appInstalled: appInstalled
      )
    }

    guard let data = existing.data else {
      let installed =
        cliAvailable || appInstalled || environment.hasParentRoot(for: targetPath, harness: harness)
      return HarnessDetectionResult(
        harness: harness,
        status: installed ? .availableNotConfigured : .notInstalled,
        targetPath: targetPath,
        cliAvailable: cliAvailable,
        appInstalled: appInstalled
      )
    }

    let status = inspectStatus(data: data, harness: harness)
    return HarnessDetectionResult(
      harness: harness,
      status: status,
      targetPath: targetPath,
      cliAvailable: cliAvailable,
      appInstalled: appInstalled
    )
  }

  public func previewInstall(
    for harness: HarnessID,
    replaceConflicting: Bool = false
  ) async throws -> HarnessInstallPlan {
    let targetPath = try environment.resolveTargetPath(for: harness)
    let existing = try readExistingWrapped(at: targetPath)

    do {
      return try computeInstallEdit(
        harness: harness,
        targetPath: targetPath,
        existingData: existing.data,
        command: environment.relayExecutableURL.path,
        args: ["mcp"],
        replaceConflicting: replaceConflicting
      ).plan
    } catch HarnessInstallerError.conflictingEntry(let reason) {
      return HarnessInstallPlan(
        harness: harness,
        targetPath: targetPath,
        redactedDiff: "# Conflict: \(reason)",
        willModify: false,
        conflictReason: reason
      )
    }
  }

  public func install(
    for harness: HarnessID,
    replaceConflicting: Bool = false,
    expectedPreimageSHA256: Data? = nil,
    preferCLI: Bool = false
  ) async throws -> HarnessInstallOutcome {
    let targetPath = try environment.resolveTargetPath(for: harness)
    let existing = try readExistingWrapped(at: targetPath)
    let preimage = expectedPreimageSHA256 ?? existing.sha256
    let command = environment.relayExecutableURL.path
    let args = ["mcp"]

    let (plan, newData, previousEntry) = try computeInstallEdit(
      harness: harness,
      targetPath: targetPath,
      existingData: existing.data,
      command: command,
      args: args,
      replaceConflicting: replaceConflicting
    )

    guard plan.willModify else {
      return HarnessInstallOutcome(plan: plan, receipt: nil, usedCLI: false, cliProbeSummary: nil)
    }

    if preferCLI,
      previousEntry == nil,
      let cliOutcome = try await attemptCLIDirectInstall(
        harness: harness,
        command: command,
        args: args,
        targetPath: targetPath,
        plan: plan
      )
    {
      return cliOutcome
    }

    try writeValidatedAtomically(
      newData, to: targetPath, format: harness.configFormat, expectedPreimage: preimage)

    let receipt = HarnessInstallReceipt(
      harness: harness,
      targetPath: targetPath,
      previousEntryJSONOrTOML: previousEntry
    )
    let probeSummary: String?
    if preferCLI && harness.supportsAutoCLI {
      if case .passed(let output) = await probeClientRegistration(for: harness) {
        probeSummary = output
      } else {
        probeSummary = nil
      }
    } else {
      probeSummary = nil
    }
    return HarnessInstallOutcome(
      plan: plan, receipt: receipt, usedCLI: false, cliProbeSummary: probeSummary)
  }

  public func undo(
    receipt: HarnessInstallReceipt,
    expectedPreimageSHA256: Data? = nil,
    preferCLI: Bool = false
  ) async throws -> HarnessUndoOutcome {
    try environment.validateUserScopeTarget(receipt.targetPath, for: receipt.harness)
    let existing = try readExistingWrapped(at: receipt.targetPath)
    let preimage = expectedPreimageSHA256 ?? existing.sha256
    let command = environment.relayExecutableURL.path
    let args = ["mcp"]

    let (changed, restored, updatedData) = try computeUndoEdit(
      receipt: receipt,
      existingData: existing.data,
      command: command,
      args: args
    )

    guard changed else {
      return HarnessUndoOutcome(
        harness: receipt.harness,
        targetPath: receipt.targetPath,
        modified: false,
        usedCLI: false,
        restoredPreviousEntry: false
      )
    }

    if let cliOutcome = try await undoViaCLIIfApplicable(receipt: receipt, preferCLI: preferCLI) {
      return cliOutcome
    }

    try writeValidatedAtomically(
      updatedData,
      to: receipt.targetPath,
      format: receipt.harness.configFormat,
      expectedPreimage: preimage
    )
    return HarnessUndoOutcome(
      harness: receipt.harness,
      targetPath: receipt.targetPath,
      modified: true,
      usedCLI: false,
      restoredPreviousEntry: restored
    )
  }

  public func probeClientRegistration(for harness: HarnessID) async -> HarnessCLIProbeResult {
    guard harness.supportsAutoCLI else { return .notApplicable }
    guard let cliURL = environment.resolveCLIExecutable(for: harness) else {
      return .cliUnavailable
    }
    let arguments: [String]
    switch harness {
    case .claudeCode: arguments = ["mcp", "list"]
    case .codexCLI: arguments = ["mcp", "list"]
    case .antigravity: arguments = ["mcp"]
    case .openClaw: arguments = ["doctor"]
    default: return .notApplicable
    }

    do {
      let result = try await processRunner.run(
        executableURL: cliURL,
        arguments: arguments,
        environment: nil,
        stdinData: nil
      )
      if result.exitCode == 0 {
        return .passed(result.stdoutString)
      }
      return .failed("exit \(result.exitCode): \(result.stderrString)")
    } catch {
      return .failed(error.localizedDescription)
    }
  }

  public func probeServer(
    profile: MCPProbeProfile = .serverDiscover,
    source: String = "messages",
    limit: Int = 5,
    transport: (any MCPProbeTransport)? = nil
  ) async throws -> HarnessMCPProbeResult {
    let activeTransport =
      transport
      ?? StdioProcessMCPTransport(
        executableURL: environment.relayExecutableURL,
        arguments: ["mcp"],
        processRunner: processRunner
      )
    return try await probe.runProbe(
      profile: profile,
      source: source,
      limit: limit,
      transport: activeTransport
    )
  }
}
