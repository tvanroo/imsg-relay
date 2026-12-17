import Foundation
import RelayReadModel

extension HarnessInstallerService {
  /// Check the actual owner-private launcher, including its command, arguments and credential.
  /// Never expose the launcher token to app UI or copy it into a pairing prompt.
  public func verifyLocalLauncher(for harness: HarnessID, identity: MCPAssistantIdentity) throws {
    _ = try checkedLauncher(for: harness, expectedIdentity: identity)
  }

  private func checkedLauncher(for harness: HarnessID, expectedIdentity: MCPAssistantIdentity)
    throws -> (URL, String, Data?, UInt16)
  {
    let target = try environment.resolveTargetPath(for: harness)
    let existing = try readExistingWrapped(at: target)
    guard let data = existing.data, let mode = existing.mode, mode & 0o077 == 0 else {
      throw HarnessInstallerError.probeFailed(
        "Reinstall the connection to restore its private configuration.")
    }
    let command = environment.relayExecutableURL.path
    let token: String?
    switch harness.configFormat {
    case .json:
      token = try jsonEditor.expandedToken(
        data: data, layout: JSONHarnessLayout(harness: harness), command: command)
    case .toml:
      token = try tomlEditor.expandedToken(content: decodeUTF8(data), command: command)
    }
    guard let token, expectedIdentity == .local(token: token) else {
      throw HarnessInstallerError.probeFailed(
        "The client configuration changed. Re-scan and review access.")
    }

    return (target, token, existing.sha256, mode)
  }

  /// Run the installed stdio launcher against discovery only. Never invoke a client-defined
  /// command or forward other environment entries from the user's config.
  public func probeAssistant(
    for harness: HarnessID, expectedIdentity: MCPAssistantIdentity
  ) async throws -> Set<MCPSource> {
    let (target, token, preimage, mode) = try checkedLauncher(
      for: harness, expectedIdentity: expectedIdentity)
    let transport = StdioProcessMCPTransport(
      executableURL: environment.relayExecutableURL, arguments: HarnessLauncher.expandedArguments,
      environment: [HarnessLauncher.environmentKey: token], processRunner: processRunner)
    let request = MCPJSONValue.object([
      "jsonrpc": .string("2.0"), "id": .int(1), "method": .string("tools/call"),
      "params": .object([
        "name": .string("sources_list"), "arguments": .object([:]),
        "_meta": .object([
          "io.modelcontextprotocol/protocolVersion": .string(HarnessProbe.defaultProtocolVersion),
          "io.modelcontextprotocol/clientCapabilities": .object([:]),
        ]),
      ]),
    ])
    let failure = HarnessInstallerError.probeFailed(
      "Couldn’t verify the assistant’s sources. Check the local launcher and retry.")
    do {
      let responses = try await transport.exchange(messages: [request.serializedData()])
      guard responses.count == 1, let line = responses.first, line.count <= 131_072 else {
        throw failure
      }
      let envelope = try MCPJSONValue.parse(line)
      guard envelope["jsonrpc"] == .string("2.0"), envelope["id"] == .int(1),
        envelope["error"] == nil,
        let result = envelope["result"], result["isError"] != .bool(true),
        let output = result["structuredContent"], let entries = output["sources"]?.arrayValue
      else { throw failure }
      try MCPToolCatalog.validateOutput(output, for: .sourcesList, revision: .expanded)
      let current = try readExistingWrapped(at: target)
      guard current.sha256 == preimage, current.mode == mode else { throw failure }
      try Task.checkCancellation()
      return Set(
        entries.compactMap { $0["source"]?.stringValue.flatMap(MCPSource.init(rawValue:)) })
    } catch {
      throw failure
    }
  }
}
