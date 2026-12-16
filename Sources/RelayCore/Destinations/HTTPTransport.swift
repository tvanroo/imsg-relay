import Foundation

#if os(macOS)
  import Security
#endif

public struct HTTPResponseData: Sendable {
  public let statusCode: Int
  public let headers: [String: String]
  public let body: Data
  public let finalURL: URL?

  public init(
    statusCode: Int,
    headers: [String: String] = [:],
    body: Data = Data(),
    finalURL: URL? = nil
  ) {
    self.statusCode = statusCode
    self.headers = headers
    self.body = body
    self.finalURL = finalURL
  }
}

public protocol HTTPTransport: Sendable {
  func send(_ request: URLRequest) async throws -> HTTPResponseData
}

private final class SelfSignedTLSDelegate: NSObject, URLSessionDelegate, Sendable {
  func urlSession(
    _ session: URLSession,
    didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
      let trust = challenge.protectionSpace.serverTrust
    {
      completionHandler(.useCredential, URLCredential(trust: trust))
      return
    }
    completionHandler(.performDefaultHandling, nil)
  }
}

public struct URLSessionHTTPTransport: HTTPTransport {
  public let allowSelfSignedTLS: Bool

  public init(allowSelfSignedTLS: Bool = false) {
    self.allowSelfSignedTLS = allowSelfSignedTLS
  }

  public func send(_ request: URLRequest) async throws -> HTTPResponseData {
    let data: Data
    let response: URLResponse
    if allowSelfSignedTLS {
      let delegate = SelfSignedTLSDelegate()
      let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
      defer { session.finishTasksAndInvalidate() }
      (data, response) = try await session.data(for: request)
    } else {
      (data, response) = try await URLSession.shared.data(for: request)
    }
    guard let http = response as? HTTPURLResponse else {
      throw DestinationError.invalidConfiguration("Non-HTTP response from HTTP endpoint")
    }
    var headers: [String: String] = [:]
    for (k, v) in http.allHeaderFields {
      if let ks = k as? String, let vs = v as? String {
        headers[ks.lowercased()] = vs
      }
    }
    return HTTPResponseData(
      statusCode: http.statusCode,
      headers: headers,
      body: data,
      finalURL: http.url
    )
  }
}
