import CryptoKit
import Foundation

public enum AWSSigV4Signer {
  public static func sign(
    request: URLRequest,
    body: Data,
    credentials: S3Credentials,
    region: String,
    service: String = "s3",
    date: Date = Date()
  ) throws -> URLRequest {
    guard let url = request.url, let host = url.host else {
      throw DestinationError.invalidConfiguration("Invalid S3 request URL")
    }
    var signed = request
    let method = (request.httpMethod ?? "GET").uppercased()
    let amzDate = formatAMZDate(date)
    let dateStamp = String(amzDate.prefix(8))
    let payloadHash = DigestUtils.sha256Hex(data: body)

    let hostHeader: String
    if let port = url.port {
      hostHeader = "\(host):\(port)"
    } else {
      hostHeader = host
    }

    signed.setValue(hostHeader, forHTTPHeaderField: "Host")
    signed.setValue(amzDate, forHTTPHeaderField: "x-amz-date")
    signed.setValue(payloadHash, forHTTPHeaderField: "x-amz-content-sha256")
    if let token = credentials.sessionToken, !token.isEmpty {
      signed.setValue(token, forHTTPHeaderField: "x-amz-security-token")
    }

    var headerMap: [String: String] = [:]
    for (k, v) in signed.allHTTPHeaderFields ?? [:] {
      headerMap[k.lowercased()] = v.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let sortedHeaderKeys = headerMap.keys.sorted()
    let canonicalHeaders =
      sortedHeaderKeys.map { "\($0):\(headerMap[$0] ?? "")\n" }.joined()
    let signedHeaders = sortedHeaderKeys.joined(separator: ";")

    let canonicalURI = url.path.isEmpty ? "/" : url.path
    let canonicalQuery = canonicalQueryString(from: url)

    let canonicalRequest = [
      method,
      canonicalURI,
      canonicalQuery,
      canonicalHeaders,
      signedHeaders,
      payloadHash,
    ].joined(separator: "\n")

    let credentialScope = "\(dateStamp)/\(region)/\(service)/aws4_request"
    let stringToSign = [
      "AWS4-HMAC-SHA256",
      amzDate,
      credentialScope,
      DigestUtils.sha256Hex(string: canonicalRequest),
    ].joined(separator: "\n")

    let signingKey = deriveSigningKey(
      secret: credentials.secretAccessKey,
      dateStamp: dateStamp,
      region: region,
      service: service
    )
    let sigData = HMAC<SHA256>.authenticationCode(
      for: Data(stringToSign.utf8), using: signingKey)
    let signature = sigData.map { String(format: "%02x", $0) }.joined()

    let authorization =
      "AWS4-HMAC-SHA256 Credential=\(credentials.accessKeyID)/\(credentialScope), SignedHeaders=\(signedHeaders), Signature=\(signature)"
    signed.setValue(authorization, forHTTPHeaderField: "Authorization")
    return signed
  }

  private static func deriveSigningKey(
    secret: String,
    dateStamp: String,
    region: String,
    service: String
  ) -> SymmetricKey {
    let kSecret = SymmetricKey(data: Data(("AWS4" + secret).utf8))
    let kDate = SymmetricKey(
      data: Data(HMAC<SHA256>.authenticationCode(for: Data(dateStamp.utf8), using: kSecret)))
    let kRegion = SymmetricKey(
      data: Data(HMAC<SHA256>.authenticationCode(for: Data(region.utf8), using: kDate)))
    let kService = SymmetricKey(
      data: Data(HMAC<SHA256>.authenticationCode(for: Data(service.utf8), using: kRegion)))
    let kSigning = SymmetricKey(
      data: Data(HMAC<SHA256>.authenticationCode(for: Data("aws4_request".utf8), using: kService)))
    return kSigning
  }

  private static func canonicalQueryString(from url: URL) -> String {
    guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
      let items = comps.queryItems, !items.isEmpty
    else {
      return ""
    }
    return
      items
      .sorted { ($0.name, $0.value ?? "") < ($1.name, $1.value ?? "") }
      .map { item in
        let n = awsEncode(item.name)
        let v = awsEncode(item.value ?? "")
        return "\(n)=\(v)"
      }
      .joined(separator: "&")
  }

  private static func awsEncode(_ raw: String) -> String {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    return raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? raw
  }

  private static func formatAMZDate(_ date: Date) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(secondsFromGMT: 0)
    f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
    return f.string(from: date)
  }
}
