import CryptoKit
import Foundation
import RelayCore

/// Bound to a particular assistant library. No host, account, or credential
/// goes into an asset reference or cursor.
struct ImmichReadConnection: Sendable {
  // A cursor is validated before the adapter fetches the next page.
  // Keep the same library selected across that suspension point.
  @TaskLocal static var pageScope: String?

  static func cursorQuery(_ query: String?, scope: String?) -> String? {
    guard let scope else { return query }
    return ReaderPrivacy.key("immich-cursor-v1", scope, query ?? "")
  }

  let baseURLs: [String]
  let apiKey: String
  let allowSelfSignedTLS: Bool
  let scope: String

  init(config: MultiRelayConfig, provider: any ImmichCredentialProviding, preferred: String?) throws
  {
    guard let destination = config.assistantImmichDestination else {
      throw MCPErrorPayload.sourceDenied()
    }
    var urls = destination.immichEndpoints.map { ImmichDestination.normalizeServerURL($0.shareURL) }
    guard !urls.isEmpty, urls.allSatisfy(Self.isValidServer) else {
      throw MCPErrorPayload.sourceDenied()
    }
    guard let key = try? provider.loadAPIKey(account: destination.keychainAccount), !key.isEmpty
    else {
      throw MCPErrorPayload.tccRequired()
    }
    let generation = config.assistantLibraryGeneration?.uuidString ?? "legacy"
    let binding = ReaderPrivacy.key(
      "immich-library-v1", generation, destination.id, destination.keychainAccount,
      String(destination.immichAllowSelfSignedTLS),
      urls.sorted().map { ReaderPrivacy.key($0) }.joined(), key)
    // 36 bytes of UUID, a separator and 20 bytes of scope fit the codec's
    // 58-byte direct mode, including photos outside the most recent page.
    scope = Data(SHA256.hash(data: Data(binding.utf8)).prefix(15)).base64EncodedString()
    if let preferred, let i = urls.firstIndex(of: preferred), i > 0 {
      urls.insert(urls.remove(at: i), at: 0)
    }
    baseURLs = urls
    apiKey = key
    allowSelfSignedTLS = destination.immichAllowSelfSignedTLS
  }

  private static func isValidServer(_ value: String) -> Bool {
    guard let url = URLComponents(string: value),
      let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
      url.host?.isEmpty == false, url.user == nil, url.password == nil,
      url.query == nil, url.fragment == nil, url.url != nil
    else { return false }
    return true
  }

  func recordKey(_ id: String) -> String { id.lowercased() + "." + scope }

  func assetID(_ key: String) -> String? {
    guard key.utf8.count == 57, key.hasSuffix("." + scope) else { return nil }
    let id = String(key.prefix(36))
    return ImmichAssetPrivacy.validID(id) ? id : nil
  }
}

/// Never forward the request, including the Immich key, to a redirected URL.
final class ImmichReadDelegate: NSObject, URLSessionTaskDelegate, Sendable {
  let allowSelfSignedTLS: Bool
  init(allowSelfSignedTLS: Bool) { self.allowSelfSignedTLS = allowSelfSignedTLS }

  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) { completionHandler(nil) }

  func urlSession(
    _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    if allowSelfSignedTLS,
      challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
      let trust = challenge.protectionSpace.serverTrust
    {
      completionHandler(.useCredential, URLCredential(trust: trust))
      return
    }
    completionHandler(.performDefaultHandling, nil)
  }
}
