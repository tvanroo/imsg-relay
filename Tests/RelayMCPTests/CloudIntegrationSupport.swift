import Darwin
import Foundation
import RelayCore
import RelayReadModel
import Testing

@testable import RelayMCP

func callRemoteMCP(
  http: NoRedirectHTTPSession, mcpURL: URL, bearer: String,
  method: String, toolName: String, arguments: [String: Any],
  measure: CloudScopeFixtures.Side? = nil
) async throws -> HTTPResult {
  // The two assistants share a license bucket. A rejected request never reached the Mac.
  let started = DispatchTime.now().uptimeNanoseconds
  func send() async throws -> HTTPResult {
    let attempt = DispatchTime.now().uptimeNanoseconds
    let reply = try await http.postJSON(
      url: mcpURL,
      headers: [
        "Authorization": "Bearer \(bearer)",
        "MCP-Protocol-Version": "2026-07-28",
        "Mcp-Method": method,
        "Mcp-Name": toolName,
      ],
      body: [
        "jsonrpc": "2.0",
        "id": 42,
        "method": method,
        "params": [
          "_meta": [
            "io.modelcontextprotocol/protocolVersion": "2026-07-28",
            "io.modelcontextprotocol/clientCapabilities": [:] as [String: Any],
          ],
          "name": toolName,
          "arguments": arguments,
        ],
      ]
    )
    let end = DispatchTime.now().uptimeNanoseconds
    // Opt-in synthetic loopback evidence. Only closed enums, counts and intervals
    // leave the process. Never log credentials, IDs, query terms or response data.
    if let measure, let tool = MCPToolName(rawValue: toolName),
      ProcessInfo.processInfo.environment["MAC_RELAY_TEST_TIMINGS"] == "1"
    {
      let source = (arguments["source"] as? String).flatMap(MCPSource.init(rawValue:))
      let result = (try? MCPJSONValue.parse(reply.data))?["result"]
      let outcome =
        reply.status != 200
        ? "http"
        : result?["isError"] == .bool(true)
          ? "denied" : result?["structuredContent"] != nil ? "success" : "invalid"
      print(
        "MCP_SAMPLE,\(measure.rawValue),\(source?.rawValue ?? "catalog"),\(tool.rawValue),"
          + "\(reply.status),\(outcome),\(reply.data.count),\(end - attempt),\(end - started)")
    }
    return reply
  }
  let response = try await send()
  guard response.status == 429 else { return response }
  let delay = try #require(response.header("Retry-After").flatMap(Int.init))
  try #require((1...3).contains(delay))
  try await Task.sleep(for: .seconds(delay))
  return try await send()
}

func formBody(_ pairs: [(String, String)]) -> Data {
  var comps = URLComponents()
  comps.queryItems = pairs.map { URLQueryItem(name: $0.0, value: $0.1) }
  return Data((comps.percentEncodedQuery ?? "").utf8)
}

func extractHostCookie(from headers: [String: String], name: String) -> String? {
  guard let raw = headers.first(where: { $0.key.lowercased() == "set-cookie" })?.value else {
    return nil
  }
  for segment in raw.split(separator: ",") {
    let trimmed = segment.trimmingCharacters(in: .whitespaces)
    if let range = trimmed.range(of: "\(name)=") {
      let rest = trimmed[range.upperBound...]
      return rest.split(separator: ";", maxSplits: 1).first.map(String.init)
    }
  }
  return nil
}

func extractCSRFToken(from html: String) -> String? {
  guard let r1 = html.range(of: "name=\"csrf\""),
    let r2 = html[r1.upperBound...].range(of: "value=\"")
  else { return nil }
  return html[r2.upperBound...].split(separator: "\"", maxSplits: 1).first.map(String.init)
}

struct HTTPResult {
  let status: Int
  let headers: [String: String]
  let data: Data
  func header(_ name: String) -> String? {
    headers.first { $0.key.lowercased() == name.lowercased() }?.value
  }
}

final class NoRedirectHTTPSession: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  private lazy var session: URLSession = {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.timeoutIntervalForRequest = 6
    cfg.httpCookieStorage = nil
    cfg.httpShouldSetCookies = false
    return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
  }()

  func close() { session.invalidateAndCancel() }

  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }

  func get(url: URL, headers: [String: String] = [:]) async throws -> HTTPResult {
    var req = URLRequest(url: url)
    req.httpMethod = "GET"
    for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
    return try await send(req)
  }

  func postJSON(
    url: URL, headers: [String: String] = [:], body: [String: Any]
  ) async throws -> HTTPResult {
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
    req.httpBody = try JSONSerialization.data(withJSONObject: body)
    return try await send(req)
  }

  func postForm(url: URL, headers: [String: String], body: Data) async throws -> HTTPResult {
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
    req.httpBody = body
    return try await send(req)
  }

  func send(_ req: URLRequest) async throws -> HTTPResult {
    let (data, res) = try await session.data(for: req)
    let http = res as! HTTPURLResponse
    var hdrs: [String: String] = [:]
    for (k, v) in http.allHeaderFields {
      if let ks = k as? String { hdrs[ks] = "\(v)" }
    }
    return HTTPResult(status: http.statusCode, headers: hdrs, data: data)
  }
}

final class E2EKeychainBackend: KeychainBackend, @unchecked Sendable {
  private let lock = NSLock()
  private var items: [String: Data] = [:]
  func copyMatching(
    service: String, account: String, returnType: KeychainReturnType
  ) -> (status: Int32, data: Data?) {
    lock.withLock {
      guard let d = items["\(service):\(account)"] else {
        return (KeychainStatus.itemNotFound, nil)
      }
      return (KeychainStatus.success, returnType == .data ? d : nil)
    }
  }
  func add(service: String, account: String, data: Data) -> Int32 {
    update(service: service, account: account, data: data)
  }
  func update(service: String, account: String, data: Data) -> Int32 {
    lock.withLock { items["\(service):\(account)"] = data }
    return KeychainStatus.success
  }
  func delete(service: String, account: String) -> Int32 {
    lock.withLock {
      items.removeValue(forKey: "\(service):\(account)") == nil
        ? KeychainStatus.itemNotFound : KeychainStatus.success
    }
  }
}

struct E2EPowerProvider: PowerAssertionProviding {
  func isOnACPower() -> Bool { true }
  func acquirePreventUserIdleSystemSleep(reason: String) throws -> UInt32 { 1 }
  func releaseAssertion(id: UInt32) {}
}

enum LocalCloudHarness {
  static let override = ProcessInfo.processInfo.environment["MAC_RELAY_TEST_CLOUD_DIR"]
  static let directory =
    override.map { URL(fileURLWithPath: $0, isDirectory: true) }
    ?? URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("mac-relay-platform/cloud")
  static let script = directory.appendingPathComponent("test/e2e-harness.ts")
  static let runner = directory.appendingPathComponent("node_modules/.bin/tsx")
  static var available: Bool {
    FileManager.default.fileExists(atPath: script.path)
      && FileManager.default.isExecutableFile(atPath: runner.path)
  }
}

func readReadyLine(from handle: FileHandle) async throws -> Data {
  var readyLine = Data()
  let deadline = Date().addingTimeInterval(15)
  while Date() < deadline {
    var descriptor = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
    let result = poll(&descriptor, 1, 100)
    if result < 0 && errno != EINTR { throw CocoaError(.fileReadUnknown) }
    if result <= 0 {
      try Task.checkCancellation()
      continue
    }
    let chunk = handle.availableData
    if chunk.isEmpty { break }
    if let nl = chunk.firstIndex(of: 0x0A) {
      readyLine.append(chunk[..<nl])
      break
    }
    readyLine.append(chunk)
  }
  return readyLine
}

actor PendingTestPair {
  private var pending: CloudPairingRequest?
  func receive(_ request: CloudPairingRequest) { pending = request }

  func waitForRequest() async throws -> CloudPairingRequest {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while pending == nil && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(25))
    }
    return try #require(pending, "No pairing request received through the local tunnel")
  }
}

// Pair-code OAuth starts with legacy choices only. It uses the same live session
// throughout the upgrade. Other cases confirm an initial expanded request.
func approveTestGrant(
  _ grant: CloudAuthorizedGrant, deviceId: String, client: LiveCloudBridgeClient
) async throws -> CloudAuthorizedGrant {
  let additions = CloudScopeFixtures.sources
  let sources = grant.requestedSources.union(additions)
  if grant.pendingApproval {
    try #require(grant.requestedContentSources == additions)
  } else {
    try #require(grant.requestedSources.isDisjoint(with: additions))
    try #require(grant.requestedContentSources.isEmpty)
    do {
      _ = try await client.updateGrant(
        deviceId: deviceId, grantId: grant.grantId, grantRevision: grant.grantRevision,
        catalogRevision: 2, sources: sources, contentSources: additions)
      Issue.record("Implicit access expansion unexpectedly accepted")
    } catch CloudBridgeError.invalidPolicy {}
  }
  let updated = try await client.updateGrant(
    deviceId: deviceId, grantId: grant.grantId, grantRevision: grant.grantRevision,
    catalogRevision: 2, sources: sources, contentSources: additions,
    approveAdditionalSources: !grant.pendingApproval)
  try #require(updated.grantId == grant.grantId && updated.clientId == grant.clientId)
  try #require(updated.contentSources == additions)
  return updated
}
