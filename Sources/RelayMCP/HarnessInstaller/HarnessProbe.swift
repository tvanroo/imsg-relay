import Foundation

public enum MCPProbeProfile: String, Codable, CaseIterable, Sendable {
  case serverDiscover = "server_discover"
  case legacyInitialize = "legacy_initialize"
}

public protocol MCPProbeTransport: Sendable {
  func exchange(messages: [Data]) async throws -> [Data]
}

public struct StdioProcessMCPTransport: MCPProbeTransport {
  public let executableURL: URL
  public let arguments: [String]
  public let environment: [String: String]?
  private let processRunner: any ProcessRunning

  public init(
    executableURL: URL,
    arguments: [String] = ["mcp"],
    environment: [String: String]? = nil,
    processRunner: any ProcessRunning = FoundationProcessRunner()
  ) {
    self.executableURL = executableURL
    self.arguments = arguments
    self.environment = environment
    self.processRunner = processRunner
  }

  public func exchange(messages: [Data]) async throws -> [Data] {
    var payload = Data()
    for message in messages {
      payload.append(message)
      if message.last != 0x0A {
        payload.append(0x0A)
      }
    }

    let result = try await processRunner.run(
      executableURL: executableURL,
      arguments: arguments,
      environment: environment,
      stdinData: payload
    )
    guard result.exitCode == 0 else {
      throw HarnessInstallerError.probeFailed(
        "MCP process exited with \(result.exitCode): \(result.stderrString)"
      )
    }

    let raw = result.stdoutString
    return
      raw
      .components(separatedBy: .newlines)
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
      .map { Data($0.utf8) }
  }
}

public struct HarnessMCPProbeResult: Equatable, Sendable {
  public let profile: MCPProbeProfile
  public let serverName: String?
  public let discoveredTools: [String]
  public let itemCount: Int
  public let passed: Bool

  public init(
    profile: MCPProbeProfile,
    serverName: String?,
    discoveredTools: [String],
    itemCount: Int,
    passed: Bool
  ) {
    self.profile = profile
    self.serverName = serverName
    self.discoveredTools = discoveredTools
    self.itemCount = itemCount
    self.passed = passed
  }
}

public struct HarnessProbe: Sendable {
  public static let defaultProtocolVersion = "2026-07-28"
  public static let legacyProtocolVersion = "2025-11-25"

  public init() {}

  public func runProbe(
    profile: MCPProbeProfile = .serverDiscover,
    source: String = "messages",
    limit: Int = 5,
    transport: any MCPProbeTransport
  ) async throws -> HarnessMCPProbeResult {
    let requests = try buildRequests(profile: profile, source: source, limit: limit)
    let rawResponses = try await transport.exchange(messages: requests)

    var byID: [Int: [String: Any]] = [:]
    for raw in rawResponses {
      guard let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
        let id = obj["id"] as? Int
      else {
        continue
      }
      byID[id] = obj
    }

    guard let handshakeResp = byID[1] else {
      throw HarnessInstallerError.probeFailed("Missing response for handshake request (id=1).")
    }
    try assertNoError(
      in: handshakeResp, step: profile == .serverDiscover ? "server/discover" : "initialize")
    let handshakeResult = handshakeResp["result"] as? [String: Any]
    let serverInfo = handshakeResult?["serverInfo"] as? [String: Any]
    let serverName = serverInfo?["name"] as? String

    guard let listResp = byID[2] else {
      throw HarnessInstallerError.probeFailed("Missing response for tools/list (id=2).")
    }
    try assertNoError(in: listResp, step: "tools/list")
    guard let listResult = listResp["result"] as? [String: Any],
      let toolsArray = listResult["tools"] as? [[String: Any]]
    else {
      throw HarnessInstallerError.probeFailed("tools/list response missing 'tools' array.")
    }

    let toolNames = toolsArray.compactMap { $0["name"] as? String }
    guard toolNames.contains("items_list") else {
      throw HarnessInstallerError.probeFailed("tools/list did not advertise 'items_list'.")
    }

    guard let callResp = byID[3] else {
      throw HarnessInstallerError.probeFailed("Missing response for items_list call (id=3).")
    }
    try assertNoError(in: callResp, step: "tools/call(items_list)")
    guard let callResult = callResp["result"] as? [String: Any] else {
      throw HarnessInstallerError.probeFailed("items_list response missing 'result'.")
    }
    if (callResult["isError"] as? Bool) == true {
      throw HarnessInstallerError.probeFailed("items_list returned isError = true.")
    }

    let itemCount = extractItemCount(from: callResult)
    return HarnessMCPProbeResult(
      profile: profile,
      serverName: serverName,
      discoveredTools: toolNames,
      itemCount: itemCount,
      passed: true
    )
  }

  private func buildRequests(
    profile: MCPProbeProfile,
    source: String,
    limit: Int
  ) throws -> [Data] {
    switch profile {
    case .serverDiscover:
      let meta: [String: Any] = [
        "io.modelcontextprotocol/protocolVersion": Self.defaultProtocolVersion,
        "io.modelcontextprotocol/clientCapabilities": [String: Any](),
      ]
      let req1: [String: Any] = [
        "jsonrpc": "2.0",
        "id": 1,
        "method": "server/discover",
        "params": ["_meta": meta],
      ]
      let req2: [String: Any] = [
        "jsonrpc": "2.0",
        "id": 2,
        "method": "tools/list",
        "params": ["_meta": meta],
      ]
      let req3: [String: Any] = [
        "jsonrpc": "2.0",
        "id": 3,
        "method": "tools/call",
        "params": [
          "name": "items_list",
          "arguments": ["source": source, "limit": limit],
          "_meta": meta,
        ],
      ]
      return try [req1, req2, req3].map(encodeJSONLine)

    case .legacyInitialize:
      let req1: [String: Any] = [
        "jsonrpc": "2.0",
        "id": 1,
        "method": "initialize",
        "params": [
          "protocolVersion": Self.legacyProtocolVersion,
          "capabilities": [String: Any](),
          "clientInfo": ["name": "mac-relay-probe", "version": "1.0.0"],
        ],
      ]
      let notif: [String: Any] = [
        "jsonrpc": "2.0",
        "method": "notifications/initialized",
        "params": [String: Any](),
      ]
      let req2: [String: Any] = [
        "jsonrpc": "2.0",
        "id": 2,
        "method": "tools/list",
        "params": [String: Any](),
      ]
      let req3: [String: Any] = [
        "jsonrpc": "2.0",
        "id": 3,
        "method": "tools/call",
        "params": [
          "name": "items_list",
          "arguments": ["source": source, "limit": limit],
        ],
      ]
      return try [req1, notif, req2, req3].map(encodeJSONLine)
    }
  }

  private func encodeJSONLine(_ dict: [String: Any]) throws -> Data {
    try JSONSerialization.data(
      withJSONObject: dict, options: [.sortedKeys, .withoutEscapingSlashes])
  }

  private func assertNoError(in response: [String: Any], step: String) throws {
    if let err = response["error"] as? [String: Any] {
      let message = (err["message"] as? String) ?? "unknown error"
      throw HarnessInstallerError.probeFailed("\(step) returned JSON-RPC error: \(message)")
    }
  }

  private func extractItemCount(from result: [String: Any]) -> Int {
    if let structured = result["structuredContent"] as? [String: Any],
      let items = structured["items"] as? [Any]
    {
      return items.count
    }
    if let items = result["items"] as? [Any] {
      return items.count
    }
    if let content = result["content"] as? [[String: Any]] {
      return content.count
    }
    return 0
  }
}
