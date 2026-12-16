import Foundation
import RelayReadModel

public enum JSONHarnessLayout: Sendable {
  case mcpServers
  case openClaw
  case vsCodeUser

  public init(harness: HarnessID) {
    switch harness {
    case .openClaw:
      self = .openClaw
    case .vsCodeCopilot:
      self = .vsCodeUser
    case .claudeDesktop, .claudeCode, .cursor, .codexCLI, .antigravity, .geminiCLI, .windsurf:
      self = .mcpServers
    }
  }
}

public struct JSONInspectResult: Equatable, Sendable {
  public let isConfigured: Bool
  public let hasConflict: Bool
  public let conflictReason: String?
  public let remoteGatewayReason: String?
  public let existingEntryJSON: String?
  public let assistantIdentity: MCPAssistantIdentity?

  public init(
    isConfigured: Bool,
    hasConflict: Bool,
    conflictReason: String?,
    remoteGatewayReason: String?,
    existingEntryJSON: String?,
    assistantIdentity: MCPAssistantIdentity? = nil
  ) {
    self.isConfigured = isConfigured
    self.hasConflict = hasConflict
    self.conflictReason = conflictReason
    self.remoteGatewayReason = remoteGatewayReason
    self.existingEntryJSON = existingEntryJSON
    self.assistantIdentity = assistantIdentity
  }
}

public struct JSONInstallEditResult: Equatable, Sendable {
  public let updatedData: Data
  public let previousEntryJSON: String?
  public let changed: Bool
  public let redactedDiff: String

  public init(
    updatedData: Data,
    previousEntryJSON: String?,
    changed: Bool,
    redactedDiff: String
  ) {
    self.updatedData = updatedData
    self.previousEntryJSON = previousEntryJSON
    self.changed = changed
    self.redactedDiff = redactedDiff
  }
}

public struct JSONUndoEditResult: Equatable, Sendable {
  public let updatedData: Data
  public let changed: Bool
  public let restoredPreviousEntry: Bool

  public init(updatedData: Data, changed: Bool, restoredPreviousEntry: Bool) {
    self.updatedData = updatedData
    self.changed = changed
    self.restoredPreviousEntry = restoredPreviousEntry
  }
}

public struct JSONConfigEditor: Sendable {
  public static let managedServerKey = "mac-relay"

  public init() {}

  public func validateJSONData(_ data: Data) throws {
    _ = try parseRootObject(data)
  }

  public func inspect(
    data: Data?,
    layout: JSONHarnessLayout,
    expectedCommand: String,
    expectedArgs: [String]
  ) throws -> JSONInspectResult {
    let root = try data.map(parseRootObject) ?? [:]

    if layout == .openClaw,
      let remoteReason = JSONDiffAndGatewayHelper.detectRemoteGateway(in: root)
    {
      return JSONInspectResult(
        isConfigured: false,
        hasConflict: false,
        conflictReason: nil,
        remoteGatewayReason: remoteReason,
        existingEntryJSON: nil
      )
    }

    let servers = try extractServersDictionary(from: root, layout: layout)
    guard let rawExisting = servers?[Self.managedServerKey] else {
      return JSONInspectResult(
        isConfigured: false,
        hasConflict: false,
        conflictReason: nil,
        remoteGatewayReason: nil,
        existingEntryJSON: nil
      )
    }

    guard let existingDict = rawExisting as? [String: Any] else {
      return JSONInspectResult(
        isConfigured: false,
        hasConflict: true,
        conflictReason: "Existing mac-relay entry is not a JSON object.",
        remoteGatewayReason: nil,
        existingEntryJSON: nil
      )
    }

    if let token = try expandedToken(existingDict, layout: layout, command: expectedCommand) {
      return JSONInspectResult(
        isConfigured: true, hasConflict: false, conflictReason: nil,
        remoteGatewayReason: nil, existingEntryJSON: nil, assistantIdentity: .local(token: token))
    }
    let existingJSON = try serializeCompactSortedJSON(existingDict)
    let canonical = canonicalEntry(layout: layout, command: expectedCommand, args: expectedArgs)
    if try entriesEqual(existingDict, canonical) {
      return JSONInspectResult(
        isConfigured: true,
        hasConflict: false,
        conflictReason: nil,
        remoteGatewayReason: nil,
        existingEntryJSON: existingJSON
      )
    }

    let reason = describeConflict(
      existing: existingDict, layout: layout, expectedCommand: expectedCommand,
      expectedArgs: expectedArgs)
    return JSONInspectResult(
      isConfigured: false,
      hasConflict: true,
      conflictReason: reason,
      remoteGatewayReason: nil,
      existingEntryJSON: nil
    )
  }

  public func applyInstall(
    data: Data?,
    layout: JSONHarnessLayout,
    command: String,
    args: [String],
    replaceExisting: Bool,
    assistantToken: String? = nil
  ) throws -> JSONInstallEditResult {
    var root = try data.map(parseRootObject) ?? [:]

    if layout == .openClaw,
      let remoteReason = JSONDiffAndGatewayHelper.detectRemoteGateway(in: root)
    {
      throw HarnessInstallerError.unsupportedRemoteGateway(remoteReason)
    }

    var servers = try extractServersDictionary(from: root, layout: layout) ?? [:]
    let launcher = try HarnessLauncher(token: assistantToken)
    guard launcher.args == args else {
      throw HarnessInstallerError.malformedConfiguration("Unexpected Mac Relay arguments.")
    }
    let canonical = canonicalEntry(
      layout: layout, command: command, args: args, token: launcher.token)

    if let rawExisting = servers[Self.managedServerKey] {
      guard let existingDict = rawExisting as? [String: Any] else {
        throw HarnessInstallerError.conflictingEntry(
          "Existing mac-relay entry is not a JSON object.")
      }
      if try entriesEqual(existingDict, canonical) {
        return JSONInstallEditResult(
          updatedData: data ?? Data(),
          previousEntryJSON: nil,
          changed: false,
          redactedDiff: "# No changes required; mac-relay is already configured."
        )
      }
      let conflict = describeConflict(
        existing: existingDict, layout: layout, expectedCommand: command, expectedArgs: args)
      let managed = try isManaged(existingDict, layout: layout, command: command)
      guard managed || replaceExisting else {
        throw HarnessInstallerError.conflictingEntry(conflict)
      }

      let prevJSON = managed ? nil : try serializeCompactSortedJSON(existingDict)
      if let prevJSON { try HarnessLauncher.checkRestorable(prevJSON) }
      servers[Self.managedServerKey] = canonical
      root = try settingServersDictionary(servers, into: root, layout: layout)
      let outData = try serializePrettyJSON(root)
      let diff = try JSONDiffAndGatewayHelper.formatRedactedDiff(
        removed: existingDict, added: canonical, layout: layout)
      return JSONInstallEditResult(
        updatedData: outData,
        previousEntryJSON: prevJSON,
        changed: true,
        redactedDiff: diff
      )
    }

    servers[Self.managedServerKey] = canonical
    root = try settingServersDictionary(servers, into: root, layout: layout)
    let outData = try serializePrettyJSON(root)
    let diff = try JSONDiffAndGatewayHelper.formatRedactedDiff(
      removed: nil, added: canonical, layout: layout)
    return JSONInstallEditResult(
      updatedData: outData,
      previousEntryJSON: nil,
      changed: true,
      redactedDiff: diff
    )
  }

  public func applyUndo(
    data: Data?,
    layout: JSONHarnessLayout,
    command: String,
    args: [String],
    previousEntryJSON: String?
  ) throws -> JSONUndoEditResult {
    guard let data else {
      return JSONUndoEditResult(updatedData: Data(), changed: false, restoredPreviousEntry: false)
    }
    var root = try parseRootObject(data)
    var servers = try extractServersDictionary(from: root, layout: layout) ?? [:]

    if let previousEntryJSON {
      let prevDict = try parseRootObject(Data(previousEntryJSON.utf8))
      if let currentRaw = servers[Self.managedServerKey] {
        guard let currentDict = currentRaw as? [String: Any] else {
          throw HarnessInstallerError.conflictingEntry(
            "Current mac-relay entry is not a JSON object.")
        }
        if try entriesEqual(currentDict, prevDict) {
          return JSONUndoEditResult(updatedData: data, changed: false, restoredPreviousEntry: false)
        }
        guard try isManaged(currentDict, layout: layout, command: command) else {
          throw HarnessInstallerError.conflictingEntry(
            "Current mac-relay entry was modified externally; refusing to overwrite on undo."
          )
        }
      }
      servers[Self.managedServerKey] = prevDict
      root = try settingServersDictionary(servers, into: root, layout: layout)
      let outData = try serializePrettyJSON(root)
      return JSONUndoEditResult(updatedData: outData, changed: true, restoredPreviousEntry: true)
    }

    guard let currentRaw = servers[Self.managedServerKey] else {
      return JSONUndoEditResult(updatedData: data, changed: false, restoredPreviousEntry: false)
    }
    guard let currentDict = currentRaw as? [String: Any],
      try isManaged(currentDict, layout: layout, command: command)
    else {
      throw HarnessInstallerError.conflictingEntry(
        "Current mac-relay entry was modified externally; refusing to remove on undo."
      )
    }

    servers.removeValue(forKey: Self.managedServerKey)
    root = try settingServersDictionary(servers, into: root, layout: layout)
    let outData = try serializePrettyJSON(root)
    return JSONUndoEditResult(updatedData: outData, changed: true, restoredPreviousEntry: false)
  }

  func expandedToken(data: Data, layout: JSONHarnessLayout, command: String) throws -> String? {
    let root = try parseRootObject(data)
    if layout == .openClaw && JSONDiffAndGatewayHelper.detectRemoteGateway(in: root) != nil {
      return nil
    }
    guard
      let entry = try extractServersDictionary(from: root, layout: layout)?[Self.managedServerKey]
        as? [String: Any]
    else { return nil }
    return try expandedToken(entry, layout: layout, command: command)
  }

  private func expandedToken(
    _ entry: [String: Any], layout: JSONHarnessLayout, command: String
  ) throws -> String? {
    guard let token = (entry["env"] as? [String: String])?[HarnessLauncher.environmentKey],
      MCPLocalAssistantCredential(token: token) != nil
    else { return nil }
    let canonical = canonicalEntry(
      layout: layout, command: command, args: HarnessLauncher.expandedArguments, token: token)
    guard try entriesEqual(entry, canonical) else { return nil }
    return token
  }

  private func isManaged(
    _ entry: [String: Any], layout: JSONHarnessLayout, command: String
  ) throws -> Bool {
    let legacy = canonicalEntry(
      layout: layout, command: command, args: HarnessLauncher.legacyArguments)
    return try entriesEqual(entry, legacy)
      || expandedToken(entry, layout: layout, command: command) != nil
  }

  private func canonicalEntry(
    layout: JSONHarnessLayout, command: String, args: [String], token: String? = nil
  )
    -> [String: Any]
  {
    var entry: [String: Any] = ["command": command, "args": args]
    if layout == .vsCodeUser { entry["type"] = "stdio" }
    if let token { entry["env"] = [HarnessLauncher.environmentKey: token] }
    return entry
  }

  private func parseRootObject(_ data: Data) throws -> [String: Any] {
    if data.isEmpty
      || (String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        .isEmpty == true)
    {
      return [:]
    }
    let parsed: Any
    do {
      parsed = try JSONSerialization.jsonObject(with: data, options: [])
    } catch {
      throw HarnessInstallerError.malformedConfiguration("Invalid JSON.")
    }
    guard let dict = parsed as? [String: Any] else {
      throw HarnessInstallerError.malformedConfiguration("Top-level JSON value must be an object.")
    }
    return dict
  }

  private func extractServersDictionary(from root: [String: Any], layout: JSONHarnessLayout) throws
    -> [String: Any]?
  {
    switch layout {
    case .mcpServers:
      guard let raw = root["mcpServers"] else { return nil }
      guard let dict = raw as? [String: Any] else {
        throw HarnessInstallerError.malformedConfiguration(
          "Expected 'mcpServers' to be a JSON object.")
      }
      return dict
    case .vsCodeUser:
      guard let raw = root["servers"] else { return nil }
      guard let dict = raw as? [String: Any] else {
        throw HarnessInstallerError.malformedConfiguration(
          "Expected 'servers' to be a JSON object.")
      }
      return dict
    case .openClaw:
      guard let rawMCP = root["mcp"] else { return nil }
      guard let mcpDict = rawMCP as? [String: Any] else {
        throw HarnessInstallerError.malformedConfiguration("Expected 'mcp' to be a JSON object.")
      }
      guard let rawServers = mcpDict["servers"] else { return nil }
      guard let serversDict = rawServers as? [String: Any] else {
        throw HarnessInstallerError.malformedConfiguration(
          "Expected 'mcp.servers' to be a JSON object.")
      }
      return serversDict
    }
  }

  private func settingServersDictionary(
    _ servers: [String: Any],
    into root: [String: Any],
    layout: JSONHarnessLayout
  ) throws -> [String: Any] {
    var updated = root
    switch layout {
    case .mcpServers:
      updated["mcpServers"] = servers
    case .vsCodeUser:
      updated["servers"] = servers
    case .openClaw:
      var mcpDict = (updated["mcp"] as? [String: Any]) ?? [:]
      mcpDict["servers"] = servers
      updated["mcp"] = mcpDict
    }
    return updated
  }

  private func entriesEqual(_ lhs: [String: Any], _ rhs: [String: Any]) throws -> Bool {
    try serializeCompactSortedJSON(lhs) == serializeCompactSortedJSON(rhs)
  }

  private func describeConflict(
    existing: [String: Any],
    layout: JSONHarnessLayout,
    expectedCommand: String,
    expectedArgs: [String]
  ) -> String {
    if existing["url"] != nil {
      return "Existing mac-relay entry uses a remote URL instead of local stdio."
    }
    if (existing["command"] as? String) != expectedCommand {
      return "Existing mac-relay entry points to a different command."
    }
    if (existing["args"] as? [String]) != expectedArgs {
      return "Existing mac-relay entry uses different arguments."
    }
    if layout == .vsCodeUser && (existing["type"] as? String) != "stdio" {
      return "Existing mac-relay entry is missing type = \"stdio\"."
    }
    return "Existing mac-relay entry contains unexpected fields."
  }

  private func serializeCompactSortedJSON(_ dict: [String: Any]) throws -> String {
    let data = try JSONSerialization.data(
      withJSONObject: dict, options: [.sortedKeys, .withoutEscapingSlashes])
    return String(decoding: data, as: UTF8.self)
  }

  private func serializePrettyJSON(_ dict: [String: Any]) throws -> Data {
    var data = try JSONSerialization.data(
      withJSONObject: dict,
      options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    )
    if data.last != 0x0A {
      data.append(0x0A)
    }
    return data
  }

}

private enum JSONDiffAndGatewayHelper {
  static func detectRemoteGateway(in root: [String: Any]) -> String? {
    let localHosts: Set<String> = ["localhost", "127.0.0.1", "::1"]
    if let topURL = root["gatewayUrl"] as? String,
      let host = URL(string: topURL)?.host?.lowercased(),
      !localHosts.contains(host)
    {
      return "gatewayUrl points to a remote host."
    }
    guard let gateway = root["gateway"] as? [String: Any] else { return nil }
    if let mode = gateway["mode"] as? String, mode.lowercased() == "remote" {
      return "gateway.mode is set to 'remote'."
    }
    if let remote = gateway["remote"] as? [String: Any], !remote.isEmpty {
      if (remote["enabled"] as? Bool) != false {
        return "gateway.remote configuration is active."
      }
    }
    if let urlString = (gateway["url"] as? String) ?? (gateway["endpoint"] as? String),
      let host = URL(string: urlString)?.host?.lowercased(),
      !localHosts.contains(host)
    {
      return "gateway URL points to a remote host."
    }
    if let host = gateway["host"] as? String, !host.isEmpty, !localHosts.contains(host.lowercased())
    {
      return "gateway.host points to a remote host."
    }
    return nil
  }

  static func formatRedactedDiff(
    removed: [String: Any]?,
    added: [String: Any],
    layout: JSONHarnessLayout
  ) throws -> String {
    let prefixKey: String
    switch layout {
    case .mcpServers: prefixKey = "mcpServers.mac-relay"
    case .openClaw: prefixKey = "mcp.servers.mac-relay"
    case .vsCodeUser: prefixKey = "servers.mac-relay"
    }
    var lines = ["# Target key: \(prefixKey)"]
    if removed != nil { lines.append("- \(prefixKey) <redacted>") }
    let addedData = try JSONSerialization.data(
      withJSONObject: redactEntry(added),
      options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    )
    for line in String(decoding: addedData, as: UTF8.self).components(separatedBy: "\n") {
      lines.append("+ \(line)")
    }
    return lines.joined(separator: "\n")
  }

  private static func redactEntry(_ dict: [String: Any]) -> [String: Any] {
    var copy = dict
    if copy["env"] != nil {
      copy["env"] = [HarnessLauncher.environmentKey: "<redacted>"]
    }
    return copy
  }
}
