import Foundation
import RelayReadModel

public enum MCPProtocolVersion: String, CaseIterable, Sendable, Equatable {
  case v20260728 = "2026-07-28"
  case v20251125 = "2025-11-25"

  public static let supportedVersionStrings: [String] = [
    v20260728.rawValue,
    v20251125.rawValue,
  ]
}

public struct MCPServerConfiguration: Sendable, Equatable {
  public var serverName: String
  public var serverVersion: String
  public var requestTimeout: Duration
  public var require2026Meta: Bool

  public init(
    serverName: String = "Mac Relay",
    serverVersion: String = "1.0.0",
    requestTimeout: Duration = .seconds(3),
    require2026Meta: Bool = false
  ) {
    self.serverName = serverName
    self.serverVersion = serverVersion
    self.requestTimeout = requestTimeout
    self.require2026Meta = require2026Meta
  }
}

public actor MCPServer {
  public static let maxNonMediaResponseBytes = 128 * 1024
  public static let maxPreviewImageBytes = 500_000
  public static let maxPreviewResponseBytes = 700_000

  private static let metaProtocolVersionKey = "io.modelcontextprotocol/protocolVersion"
  private static let metaClientCapabilitiesKey = "io.modelcontextprotocol/clientCapabilities"

  let service: any ReadModelServiceProtocol
  let policyReloadHandler: (@Sendable () -> Void)?
  let callerProvider: @Sendable () -> MCPCallerKind
  let phoneAccess: MCPPhoneAccess?
  let mail: MCPMailAccess?
  let localPairing: MCPLocalPairing?
  let configuration: MCPServerConfiguration

  private var activeProtocolVersion: MCPProtocolVersion = .v20260728
  private var isInitialized: Bool = false
  var notificationSession = false
  private(set) var initializedVersion: MCPProtocolVersion?
  let accessMonitor: MCPAccessMonitor?

  public init(
    service: any ReadModelServiceProtocol,
    policyStore: MCPPolicyStore? = nil,
    caller: MCPCallerKind = .local,
    configuration: MCPServerConfiguration = MCPServerConfiguration(),
    assistantMail: AssistantMailStore? = nil,
    phoneRegistry: PhoneRegistry = PhoneRegistry(),
    localPairing: MCPLocalPairing? = nil
  ) {
    self.localPairing = localPairing
    self.service = service
    let mail = MCPMailAccess(store: assistantMail, policy: policyStore)
    self.phoneAccess = policyStore.map { MCPPhoneAccess(policy: $0, registry: phoneRegistry) }
    self.mail = mail
    self.accessMonitor = policyStore.flatMap {
      caller.isRemote
        ? nil
        : MCPAccessMonitor(
          policy: $0, caller: caller, mail: mail,
          pairing: localPairing)
    }
    if let policyStore {
      self.policyReloadHandler = { _ = policyStore.reload() }
    } else {
      self.policyReloadHandler = nil
    }
    self.callerProvider = { caller }
    self.configuration = configuration
  }

  public init(
    service: any ReadModelServiceProtocol,
    policyReloadHandler: (@Sendable () -> Void)?,
    callerProvider: @escaping @Sendable () -> MCPCallerKind,
    configuration: MCPServerConfiguration = MCPServerConfiguration()
  ) {
    self.service = service
    self.policyReloadHandler = policyReloadHandler
    self.accessMonitor = nil
    self.localPairing = nil
    self.phoneAccess = nil
    self.mail = nil
    self.callerProvider = callerProvider
    self.configuration = configuration
  }

  // Only the authenticated tunnel path may supply cloud assistant scopes.
  init(
    tunnelParent: MCPServer, permissions: CloudCallPermissions,
    sessionIsCurrent: @escaping @Sendable () -> Bool
  ) {
    self.service = tunnelParent.service
    self.policyReloadHandler = tunnelParent.policyReloadHandler
    self.callerProvider = { permissions.caller }
    self.configuration = tunnelParent.configuration
    self.accessMonitor = nil
    self.localPairing = nil
    self.phoneAccess = nil  // Gateway has no phone scope yet.
    self.mail = tunnelParent.mail?.scoped(to: permissions, sessionIsCurrent: sessionIsCurrent)
  }

  public var currentProtocolVersion: MCPProtocolVersion {
    activeProtocolVersion
  }

  public var hasInitializedNotification: Bool {
    isInitialized
  }

  public func handleLine(_ line: String) async -> String? {
    guard let responseData = await handleLine(Data(line.utf8)) else {
      return nil
    }
    return String(data: responseData, encoding: .utf8)
  }

  public func handleLine(_ lineData: Data) async -> Data? {
    await prepareLine(lineData)?.resolve()
  }

  // The transport runs the last check only once the previous reply has finished
  // writing. Parsing, tool execution and serialization can still run concurrently.
  func prepareLine(_ lineData: Data) async -> MCPStdioReply? {
    let parsed: MCPJSONValue
    do {
      parsed = try MCPJSONValue.parse(lineData, rejectDuplicateKeys: true)
    } catch {
      return try? MCPStdioReply(
        makeErrorEnvelope(id: .null, code: -32700, message: "Parse error").serializedData())
    }
    guard parsed["method"] == .string("tools/call"), let id = parsed["id"] else {
      guard let bytes = try? await handleMessage(parsed)?.serializedData() else { return nil }
      return MCPStdioReply(bytes)
    }
    let deadline = ContinuousClock.now.advanced(by: configuration.requestTimeout)
    let checks = MCPAuthorizationChecks()
    return await MCPReadBudget.$checks.withValue(checks) {
      // Capture the same per-request override as dispatchRequest before any
      // suspension. Invalid metadata never produces a structured success.
      let version =
        parsed["params"]?["_meta"]?[Self.metaProtocolVersionKey]?.stringValue
        .flatMap(MCPProtocolVersion.init(rawValue:)) ?? activeProtocolVersion
      let caller = callerProvider()
      policyReloadHandler?()
      let verify = service.makeReturnCheck(caller: caller)
      guard let response = await handleMessage(parsed), let bytes = try? response.serializedData()
      else { return nil }
      guard response["result"]?["structuredContent"] != nil else { return MCPStdioReply(bytes) }
      return MCPStdioReply {
        do {
          try await MCPReadBudget.$checks.withValue(checks) {
            try await MCPRequestDeadline.run(until: deadline) {
              self.policyReloadHandler?()
              try await verify()
              guard self.callerProvider() == caller else { throw MCPErrorPayload.consentChanged() }
            }
          }
          return bytes
        } catch {
          if Task.isCancelled { return nil }
          let payload = error as? MCPErrorPayload ?? .serviceUnavailable()
          return try? await self.makeToolErrorEnvelope(
            id: id, payload: payload, protocolVersion: version
          ).serializedData()
        }
      }
    }
  }

  public func handleMessage(_ message: MCPJSONValue) async -> MCPJSONValue? {
    guard let root = message.objectValue else {
      return makeErrorEnvelope(id: .null, code: -32600, message: "Invalid Request")
    }

    let hasID = root.keys.contains("id")
    let rawID = root["id"]
    if hasID, !isValidRequestID(rawID) {
      return makeErrorEnvelope(id: .null, code: -32600, message: "Invalid Request")
    }
    let responseID: MCPJSONValue? = hasID ? (rawID ?? .null) : nil

    guard root["jsonrpc"]?.stringValue == "2.0",
      let method = root["method"]?.stringValue,
      !method.isEmpty
    else {
      guard let responseID else { return nil }
      return makeErrorEnvelope(id: responseID, code: -32600, message: "Invalid Request")
    }

    let params: [String: MCPJSONValue]
    if let rawParams = root["params"] {
      guard let obj = rawParams.objectValue else {
        guard let responseID else { return nil }
        return makeErrorEnvelope(id: responseID, code: -32602, message: "Invalid params")
      }
      params = obj
    } else {
      params = [:]
    }

    // Notifications have no id and MUST NOT produce a JSON-RPC response.
    if responseID == nil {
      handleNotification(method: method)
      return nil
    }
    guard let id = responseID else { return nil }

    return await dispatchRequest(id: id, method: method, params: params)
  }

  private func handleNotification(method: String) {
    if method == "notifications/initialized" {
      isInitialized = true
    }
  }

  private func dispatchRequest(
    id: MCPJSONValue,
    method: String,
    params: [String: MCPJSONValue]
  ) async -> MCPJSONValue? {
    do {
      switch method {
      case "server/discover":
        let result = try handleDiscover(params: params)
        return makeResultEnvelope(id: id, result: result)

      case "initialize":
        let result = try handleInitialize(params: params)
        if notificationSession { await accessMonitor?.reset() }
        return makeResultEnvelope(id: id, result: result)

      case "ping":
        _ = try validateMeta(in: params, requireFor2026: false)
        guard Set(params.keys).isSubset(of: ["_meta"]) else {
          throw RPCDispatchError.invalidParams
        }
        return makeResultEnvelope(id: id, result: .object([:]))

      case "tools/list":
        let effectiveVersion = try validateMeta(
          in: params, requireFor2026: configuration.require2026Meta)
        let result = try await handleToolsList(params: params, protocolVersion: effectiveVersion)
        return makeResultEnvelope(id: id, result: result)

      case "tools/call":
        let effectiveVersion = try validateMeta(
          in: params, requireFor2026: configuration.require2026Meta)
        return await handleToolsCall(id: id, params: params, protocolVersion: effectiveVersion)

      default:
        return makeErrorEnvelope(id: id, code: -32601, message: "Method not found")
      }
    } catch let error as RPCDispatchError {
      return error.toEnvelope(id: id)
    } catch is CancellationError {
      if Task.isCancelled { return nil }
      return makeErrorEnvelope(id: id, code: -32603, message: "Internal error")
    } catch {
      return makeErrorEnvelope(id: id, code: -32603, message: "Internal error")
    }
  }

  private func handleDiscover(params: [String: MCPJSONValue]) throws -> MCPJSONValue {
    guard Set(params.keys).isSubset(of: ["_meta"]) else {
      throw RPCDispatchError.invalidParams
    }
    let metaVersion = try validateMeta(in: params, requireFor2026: false)
    activeProtocolVersion = metaVersion
    initializedVersion = nil

    var result: [String: MCPJSONValue] = [
      "protocolVersion": .string(MCPProtocolVersion.v20260728.rawValue),
      "capabilities": .object([
        "tools": .object(["listChanged": .bool(false)])
      ]),
      "instructions": .string(Self.accessInstructions),
      "serverInfo": .object([
        "name": .string(configuration.serverName),
        "version": .string(configuration.serverVersion),
      ]),
    ]
    if metaVersion == .v20260728 {
      result["resultType"] = .string("complete")
    }
    return .object(result)
  }

  private func handleInitialize(params: [String: MCPJSONValue]) throws -> MCPJSONValue {
    guard Set(params.keys).isSubset(of: ["protocolVersion", "capabilities", "clientInfo", "_meta"])
    else {
      throw RPCDispatchError.invalidParams
    }
    _ = try validateMeta(in: params, requireFor2026: false)

    if let capabilities = params["capabilities"], capabilities.objectValue == nil {
      throw RPCDispatchError.invalidParams
    }
    if let clientInfo = params["clientInfo"], clientInfo.objectValue == nil {
      throw RPCDispatchError.invalidParams
    }

    let negotiated: MCPProtocolVersion
    if let rawVersion = params["protocolVersion"] {
      guard let requested = rawVersion.stringValue else {
        throw RPCDispatchError.invalidParams
      }
      negotiated = requested == MCPProtocolVersion.v20260728.rawValue ? .v20260728 : .v20251125
    } else {
      negotiated = .v20251125
    }

    activeProtocolVersion = negotiated
    isInitialized = false
    initializedVersion = negotiated

    var result: [String: MCPJSONValue] = [
      "protocolVersion": .string(negotiated.rawValue),
      "capabilities": .object([
        "tools": .object(["listChanged": .bool(notificationSession && negotiated == .v20251125)])
      ]),
      "instructions": .string(Self.accessInstructions),
      "serverInfo": .object([
        "name": .string(configuration.serverName),
        "version": .string(configuration.serverVersion),
      ]),
    ]
    if negotiated == .v20260728 {
      result["resultType"] = .string("complete")
    }
    return .object(result)
  }

}

extension MCPServer {
  private func handleToolsList(
    params: [String: MCPJSONValue],
    protocolVersion: MCPProtocolVersion
  ) async throws -> MCPJSONValue {
    guard Set(params.keys).isSubset(of: ["cursor", "_meta"]) else {
      throw RPCDispatchError.invalidParams
    }
    if let cursor = params["cursor"], cursor.stringValue == nil {
      throw RPCDispatchError.invalidParams
    }
    let caller = callerProvider()
    let catalog = MCPToolCatalog.toolsListJSONValue(revision: caller.catalogRevision)
    var additional = await mail?.descriptors(for: caller) ?? []
    if (try? phoneAccess?.visible(caller).isEmpty) == false {
      additional.append(MCPPhoneAccess.descriptor)
    }
    if await localPairing?.available(for: caller) == true { additional.append(Self.setupTool) }
    guard callerProvider() == caller else { throw RPCDispatchError.invalidParams }
    var result: [String: MCPJSONValue] = [
      "tools": .array((catalog.arrayValue ?? []) + additional)
    ]
    if protocolVersion == .v20260728 {
      result["resultType"] = .string("complete")
    }
    return .object(result)
  }
}

extension MCPServer {
  private func validateMeta(
    in params: [String: MCPJSONValue],
    requireFor2026: Bool
  ) throws -> MCPProtocolVersion {
    guard let rawMeta = params["_meta"] else {
      if requireFor2026 && activeProtocolVersion == .v20260728 {
        throw RPCDispatchError.invalidParams
      }
      return activeProtocolVersion
    }
    guard let meta = rawMeta.objectValue else {
      throw RPCDispatchError.invalidParams
    }

    var effectiveVersion = activeProtocolVersion
    if let rawVersion = meta[Self.metaProtocolVersionKey] {
      guard let versionString = rawVersion.stringValue else {
        throw RPCDispatchError.invalidParams
      }
      guard let parsedVersion = MCPProtocolVersion(rawValue: versionString) else {
        throw RPCDispatchError.unsupportedVersion
      }
      effectiveVersion = parsedVersion
    } else if requireFor2026 && activeProtocolVersion == .v20260728 {
      throw RPCDispatchError.invalidParams
    }

    if let rawCaps = meta[Self.metaClientCapabilitiesKey] {
      guard rawCaps.objectValue != nil else {
        throw RPCDispatchError.invalidParams
      }
    } else if requireFor2026 && effectiveVersion == .v20260728 {
      throw RPCDispatchError.invalidParams
    }

    return effectiveVersion
  }

  func makeResultEnvelope(id: MCPJSONValue, result: MCPJSONValue) -> MCPJSONValue {
    .object([
      "jsonrpc": .string("2.0"),
      "id": id,
      "result": result,
    ])
  }

  func makeErrorEnvelope(
    id: MCPJSONValue,
    code: Int64,
    message: String,
    data: MCPJSONValue? = nil
  ) -> MCPJSONValue {
    var errorObj: [String: MCPJSONValue] = [
      "code": .int(code),
      "message": .string(message),
    ]
    if let data {
      errorObj["data"] = data
    }
    return .object([
      "jsonrpc": .string("2.0"),
      "id": id,
      "error": .object(errorObj),
    ])
  }

  private func isValidRequestID(_ value: MCPJSONValue?) -> Bool {
    guard let value else { return false }
    switch value {
    case .string(let id):
      // Echoed in every result and error. Bound even pathologically escaped IDs.
      return id.utf8.count <= 4096
    case .int, .null:
      return true
    case .double, .bool, .array, .object:
      return false
    }
  }
}

private enum RPCDispatchError: Error {
  case invalidParams
  case unsupportedVersion

  func toEnvelope(id: MCPJSONValue) -> MCPJSONValue {
    switch self {
    case .invalidParams:
      return .object([
        "jsonrpc": .string("2.0"),
        "id": id,
        "error": .object([
          "code": .int(-32602),
          "message": .string("Invalid params"),
        ]),
      ])
    case .unsupportedVersion:
      return .object([
        "jsonrpc": .string("2.0"),
        "id": id,
        "error": .object([
          "code": .int(-32022),
          "message": .string("Unsupported protocol version"),
          "data": .object([
            "supportedVersions": .array(
              MCPProtocolVersion.supportedVersionStrings.map { .string($0) })
          ]),
        ]),
      ])
    }
  }
}
