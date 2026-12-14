import CryptoKit
import Foundation

public enum CloudWebSocketMessage: Equatable, Sendable {
  case text(String)
  case data(Data)
}

public protocol CloudWebSocketConnection: Sendable {
  func resume()
  func send(_ message: CloudWebSocketMessage) async throws
  func receive() async throws -> CloudWebSocketMessage
  func sendPing() async throws
  func close(code: URLSessionWebSocketTask.CloseCode, reason: Data?)
}

public protocol CloudWebSocketFactory: Sendable {
  func makeConnection(url: URL, protocols: [String]) -> any CloudWebSocketConnection
}

public final class URLSessionCloudWebSocketFactory: CloudWebSocketFactory, @unchecked Sendable {
  private let session: URLSession

  public init() {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
    cfg.urlCache = nil
    cfg.httpCookieStorage = nil
    cfg.httpShouldSetCookies = false
    self.session = URLSession(configuration: cfg)
  }

  public func makeConnection(url: URL, protocols: [String]) -> any CloudWebSocketConnection {
    let task = session.webSocketTask(with: url, protocols: protocols)
    task.maximumMessageSize = 1_048_576
    return URLSessionWSConnection(task: task)
  }
}

private final class URLSessionWSConnection: CloudWebSocketConnection, @unchecked Sendable {
  private let task: URLSessionWebSocketTask
  init(task: URLSessionWebSocketTask) { self.task = task }
  func resume() { task.resume() }

  func send(_ message: CloudWebSocketMessage) async throws {
    switch message {
    case .text(let s): try await task.send(.string(s))
    case .data(let d): try await task.send(.data(d))
    }
  }

  func receive() async throws -> CloudWebSocketMessage {
    switch try await task.receive() {
    case .string(let s): return .text(s)
    case .data(let d): return .data(d)
    @unknown default: throw CloudTunnelError.invalidProtocolFrame("Unsupported WS frame.")
    }
  }

  func sendPing() async throws {
    try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
      task.sendPing { err in
        if let err { c.resume(throwing: err) } else { c.resume() }
      }
    }
  }

  func close(code: URLSessionWebSocketTask.CloseCode, reason: Data?) {
    task.cancel(with: code, reason: reason)
  }
}

public enum CloudTunnelConnectionState: Equatable, Sendable {
  case disconnected, connecting, connected, sleeping, stopped
}

public enum CloudTunnelError: Error, Equatable, Sendable {
  case missingGatewayPublicKey, heartbeatTimedOut
  case wireSizeExceeded(Int)
  case invalidConfiguration(String)
  case invalidProtocolFrame(String)
  case invalidCallPayload(String)
  case serverDisconnected(String?)
}

public struct CloudTunnelConfiguration: Sendable {
  public var deviceId, presenceGroup: String
  public var initialPolicyVersion: Int
  public var joinGroups: [String]
  public var heartbeatInterval, heartbeatTimeout: Duration
  public var presenceTTLSeconds: Int64
  public var minBackoffSeconds, maxBackoffSeconds: Double
  public var pinnedGatewayPublicKey: Curve25519.Signing.PublicKey?
  public var allowInsecureLocalWS: Bool

  public init(
    deviceId: String, initialPolicyVersion: Int = 1, presenceGroup: String = "presence",
    joinGroups: [String] = [], heartbeatInterval: Duration = .seconds(10),
    heartbeatTimeout: Duration = .seconds(25), presenceTTLSeconds: Int64 = 25,
    minBackoffSeconds: Double = 1, maxBackoffSeconds: Double = 60,
    pinnedGatewayPublicKey: Curve25519.Signing.PublicKey? = nil,
    allowInsecureLocalWS: Bool = false
  ) {
    self.deviceId = deviceId
    self.initialPolicyVersion = max(0, initialPolicyVersion)
    self.presenceGroup = presenceGroup
    self.joinGroups = joinGroups
    self.heartbeatInterval = heartbeatInterval
    self.heartbeatTimeout = heartbeatTimeout
    self.presenceTTLSeconds = presenceTTLSeconds
    self.minBackoffSeconds = max(0.01, minBackoffSeconds)
    self.maxBackoffSeconds = max(self.minBackoffSeconds, maxBackoffSeconds)
    self.pinnedGatewayPublicKey = pinnedGatewayPublicKey
    self.allowInsecureLocalWS = allowInsecureLocalWS
  }
}
