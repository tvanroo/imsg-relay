import Foundation

public struct EndpointProbeResult: Sendable, Equatable {
  public enum Status: String, Codable, Sendable, Equatable {
    case verified
    case suggestedAlternative
    case selfSignedTLS
    case unreachable
  }

  public let status: Status
  public let input: String
  public let resolvedURL: String?
  public let immichVersion: String?
  public let detail: String
  public let triedURLs: [String]

  public init(
    status: Status,
    input: String,
    resolvedURL: String? = nil,
    immichVersion: String? = nil,
    detail: String,
    triedURLs: [String] = []
  ) {
    self.status = status
    self.input = input
    self.resolvedURL = resolvedURL
    self.immichVersion = immichVersion
    self.detail = detail
    self.triedURLs = triedURLs
  }
}

private struct ImmichPingPayload: Decodable {
  let res: String?
}

private struct ImmichVersionPayload: Decodable {
  let major: Int
  let minor: Int
  let patch: Int
}

public struct ImmichEndpointProbe: Sendable {
  public static let httpsLikelyPorts: Set<String> = ["443", "8443", "9443"]

  public static func isIPv4Literal(_ host: String) -> Bool {
    let octets = host.split(separator: ".", omittingEmptySubsequences: false)
    guard octets.count == 4 else { return false }
    return octets.allSatisfy { part in
      guard let v = Int(part), v >= 0, v <= 255, String(v) == part else { return false }
      return true
    }
  }

  public static func candidateURLs(for raw: String) -> (
    primary: [String], fallbacks: [String], explicitHTTPS: Bool
  ) {
    var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    while trimmed.hasSuffix("/") {
      trimmed.removeLast()
    }
    guard !trimmed.isEmpty else {
      return ([], [], false)
    }

    let lower = trimmed.lowercased()
    if lower.hasPrefix("https://") {
      let withoutScheme = String(trimmed.dropFirst("https://".count))
      let firstSlash = withoutScheme.firstIndex(of: "/")
      let hostPort = firstSlash.map { String(withoutScheme[..<$0]) } ?? withoutScheme
      let pathSuffix = firstSlash.map { String(withoutScheme[$0...]) } ?? ""

      var fallbacks: [String] = []
      if hostPort.contains(":") {
        fallbacks.append("http://\(hostPort)\(pathSuffix)")
      } else {
        let hostLower = hostPort.lowercased()
        let isLocal = isIPv4Literal(hostLower) || hostLower == "localhost"
          || hostLower.hasSuffix(".local") || !hostLower.contains(".")
        if isLocal {
          fallbacks.append("http://\(hostPort):2283\(pathSuffix)")
        }
        fallbacks.append("http://\(hostPort)\(pathSuffix)")
      }
      return ([trimmed], deduplicated(fallbacks), true)
    }

    if lower.hasPrefix("http://") {
      let withoutScheme = String(trimmed.dropFirst("http://".count))
      let firstSlash = withoutScheme.firstIndex(of: "/")
      let hostPort = firstSlash.map { String(withoutScheme[..<$0]) } ?? withoutScheme
      let pathSuffix = firstSlash.map { String(withoutScheme[$0...]) } ?? ""

      var fallbacks: [String] = ["https://\(hostPort)\(pathSuffix)"]
      if !hostPort.contains(":") {
        let hostLower = hostPort.lowercased()
        let isLocal = isIPv4Literal(hostLower) || hostLower == "localhost"
          || hostLower.hasSuffix(".local") || !hostLower.contains(".")
        if isLocal {
          fallbacks.append("http://\(hostPort):2283\(pathSuffix)")
          fallbacks.append("https://\(hostPort):2283\(pathSuffix)")
        }
        if pathSuffix.isEmpty {
          fallbacks.append("https://\(hostPort)/immich")
        }
      }
      return ([trimmed], deduplicated(fallbacks), false)
    }

    // Scheme-less input: host, host:port, or host/path
    let firstSlash = trimmed.firstIndex(of: "/")
    let hostPort = firstSlash.map { String(trimmed[..<$0]) } ?? trimmed
    let pathSuffix = firstSlash.map { String(trimmed[$0...]) } ?? ""

    if let colonIdx = hostPort.lastIndex(of: ":") {
      let portStr = String(hostPort[hostPort.index(after: colonIdx)...])
      if httpsLikelyPorts.contains(portStr) {
        return (
          ["https://\(hostPort)\(pathSuffix)", "http://\(hostPort)\(pathSuffix)"],
          [],
          false
        )
      }
      return (
        ["http://\(hostPort)\(pathSuffix)", "https://\(hostPort)\(pathSuffix)"],
        [],
        false
      )
    }

    let hostLower = hostPort.lowercased()
    let isLocalLike = isIPv4Literal(hostLower) || hostLower == "localhost"
      || hostLower.hasSuffix(".local") || !hostLower.contains(".")

    var primary: [String] = []
    if isLocalLike {
      primary = [
        "http://\(hostPort):2283\(pathSuffix)",
        "https://\(hostPort):2283\(pathSuffix)",
        "https://\(hostPort)\(pathSuffix)",
        "http://\(hostPort)\(pathSuffix)",
      ]
    } else {
      primary = [
        "https://\(hostPort)\(pathSuffix)",
        "https://\(hostPort):2283\(pathSuffix)",
        "http://\(hostPort):2283\(pathSuffix)",
        "http://\(hostPort)\(pathSuffix)",
      ]
    }

    var fallbacks: [String] = []
    if pathSuffix.isEmpty {
      fallbacks.append("https://\(hostPort)/immich")
      fallbacks.append("http://\(hostPort):2283/immich")
    }
    return (deduplicated(primary), deduplicated(fallbacks), false)
  }

  public static func probe(
    _ raw: String,
    allowSelfSignedTLS: Bool = false,
    timeoutSeconds: TimeInterval = 2.0,
    transport: (any HTTPTransport)? = nil
  ) async -> EndpointProbeResult {
    let plan = candidateURLs(for: raw)
    guard !plan.primary.isEmpty else {
      return EndpointProbeResult(
        status: .unreachable,
        input: raw,
        detail: "Enter an Immich IP, hostname, or URL."
      )
    }

    let activeTransport = transport ?? URLSessionHTTPTransport(allowSelfSignedTLS: allowSelfSignedTLS)
    var tried: [String] = []
    var selfSignedCandidateURL: String? = nil
    var errors: [String] = []

    // Phase 1: Try primary candidates (verified directly if reachable)
    for base in plan.primary {
      tried.append(base)
      switch await probeSingleCandidate(
        base: base,
        timeoutSeconds: timeoutSeconds,
        transport: activeTransport
      ) {
      case .pong(let canonicalURL, let version):
        let verLabel = version.map { "Immich \($0)" } ?? "Immich"
        return EndpointProbeResult(
          status: .verified,
          input: raw,
          resolvedURL: canonicalURL,
          immichVersion: version,
          detail: "Verified \(verLabel) at \(canonicalURL)",
          triedURLs: tried
        )
      case .selfSignedTLS(let url):
        if selfSignedCandidateURL == nil {
          selfSignedCandidateURL = url
        }
        errors.append("\(base): self-signed/untrusted TLS certificate")
      case .failed(let reason):
        errors.append("\(base): \(reason)")
      }
    }

    // If explicit HTTPS hit a self-signed TLS cert and allowSelfSignedTLS was false,
    // surface selfSignedTLS immediately without suggesting an HTTP downgrade.
    if plan.explicitHTTPS, let sslURL = selfSignedCandidateURL {
      return EndpointProbeResult(
        status: .selfSignedTLS,
        input: raw,
        resolvedURL: sslURL,
        detail:
          "HTTPS at \(sslURL) uses a self-signed or untrusted certificate. Enable 'Allow Self-Signed HTTPS Certificates' to trust it.",
        triedURLs: tried
      )
    }

    // Phase 2: Try fallbacks
    for base in plan.fallbacks {
      if tried.contains(base) { continue }
      tried.append(base)
      switch await probeSingleCandidate(
        base: base,
        timeoutSeconds: timeoutSeconds,
        transport: activeTransport
      ) {
      case .pong(let canonicalURL, let version):
        let verLabel = version.map { "Immich \($0)" } ?? "Immich"
        if plan.explicitHTTPS {
          return EndpointProbeResult(
            status: .suggestedAlternative,
            input: raw,
            resolvedURL: canonicalURL,
            immichVersion: version,
            detail:
              "HTTPS failed, but \(verLabel) responded on \(canonicalURL). Click 'Use \(canonicalURL)' to switch.",
            triedURLs: tried
          )
        }
        return EndpointProbeResult(
          status: .verified,
          input: raw,
          resolvedURL: canonicalURL,
          immichVersion: version,
          detail: "Verified \(verLabel) at \(canonicalURL)",
          triedURLs: tried
        )
      case .selfSignedTLS(let url):
        if selfSignedCandidateURL == nil {
          selfSignedCandidateURL = url
        }
        errors.append("\(base): self-signed/untrusted TLS certificate")
      case .failed(let reason):
        errors.append("\(base): \(reason)")
      }
    }

    if let sslURL = selfSignedCandidateURL {
      return EndpointProbeResult(
        status: .selfSignedTLS,
        input: raw,
        resolvedURL: sslURL,
        detail:
          "HTTPS at \(sslURL) uses a self-signed or untrusted certificate. Enable 'Allow Self-Signed HTTPS Certificates' to use it.",
        triedURLs: tried
      )
    }

    let summary = errors.prefix(2).joined(separator: "; ")
    return EndpointProbeResult(
      status: .unreachable,
      input: raw,
      detail: summary.isEmpty
        ? "No Immich server responded for '\(raw)'."
        : "No Immich server responded (\(summary)).",
      triedURLs: tried
    )
  }

  private enum SingleProbeOutcome {
    case pong(canonicalURL: String, version: String?)
    case selfSignedTLS(String)
    case failed(String)
  }

  private static func probeSingleCandidate(
    base: String,
    timeoutSeconds: TimeInterval,
    transport: any HTTPTransport
  ) async -> SingleProbeOutcome {
    var cleanBase = base.trimmingCharacters(in: .whitespacesAndNewlines)
    while cleanBase.hasSuffix("/") {
      cleanBase.removeLast()
    }
    let pingRoot = cleanBase.hasSuffix("/api") ? cleanBase : "\(cleanBase)/api"
    guard let pingURL = URL(string: "\(pingRoot)/server/ping") else {
      return .failed("invalid URL")
    }

    var req = URLRequest(url: pingURL)
    req.httpMethod = "GET"
    req.timeoutInterval = timeoutSeconds
    req.setValue("application/json", forHTTPHeaderField: "Accept")
    // Security rule: NEVER attach x-api-key on unauthenticated probe requests.

    do {
      let resp = try await transport.send(req)
      guard (200..<300).contains(resp.statusCode) else {
        return .failed("HTTP \(resp.statusCode)")
      }
      guard let payload = try? JSONDecoder().decode(ImmichPingPayload.self, from: resp.body),
        payload.res?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "pong"
      else {
        return .failed("not an Immich server")
      }

      let canonical = canonicalBaseURL(fromFinalURL: resp.finalURL, fallbackBase: cleanBase)
      let version = await fetchVersion(
        base: canonical,
        timeoutSeconds: timeoutSeconds,
        transport: transport
      )
      return .pong(canonicalURL: canonical, version: version)
    } catch {
      if isUntrustedCertificateError(error) {
        return .selfSignedTLS(cleanBase)
      }
      return .failed(error.localizedDescription)
    }
  }

  private static func fetchVersion(
    base: String,
    timeoutSeconds: TimeInterval,
    transport: any HTTPTransport
  ) async -> String? {
    let apiRoot = base.hasSuffix("/api") ? base : "\(base)/api"
    guard let url = URL(string: "\(apiRoot)/server/version") else { return nil }
    var req = URLRequest(url: url)
    req.httpMethod = "GET"
    req.timeoutInterval = timeoutSeconds
    req.setValue("application/json", forHTTPHeaderField: "Accept")
    guard let resp = try? await transport.send(req),
      (200..<300).contains(resp.statusCode),
      let ver = try? JSONDecoder().decode(ImmichVersionPayload.self, from: resp.body)
    else {
      return nil
    }
    return "v\(ver.major).\(ver.minor).\(ver.patch)"
  }

  static func canonicalBaseURL(fromFinalURL finalURL: URL?, fallbackBase: String) -> String {
    guard let finalURL,
      let scheme = finalURL.scheme?.lowercased(),
      let host = finalURL.host
    else {
      return fallbackBase
    }

    var path = finalURL.path
    if path.hasSuffix("/api/server/ping") {
      path.removeLast("/api/server/ping".count)
    } else if path.hasSuffix("/server/ping") {
      path.removeLast("/server/ping".count)
    }
    while path.hasSuffix("/") {
      path.removeLast()
    }

    let portPart: String
    if let port = finalURL.port {
      if (scheme == "http" && port == 80) || (scheme == "https" && port == 443) {
        portPart = ""
      } else {
        portPart = ":\(port)"
      }
    } else {
      portPart = ""
    }

    return "\(scheme)://\(host)\(portPart)\(path)"
  }

  static func isUntrustedCertificateError(_ error: Error) -> Bool {
    if let urlErr = error as? URLError {
      switch urlErr.code {
      case .serverCertificateUntrusted,
        .serverCertificateHasUnknownRoot,
        .serverCertificateHasBadDate,
        .serverCertificateNotYetValid:
        return true
      default:
        break
      }
    }
    let ns = error as NSError
    if ns.domain == NSURLErrorDomain {
      let certCodes: Set<Int> = [
        NSURLErrorServerCertificateUntrusted,
        NSURLErrorServerCertificateHasUnknownRoot,
        NSURLErrorServerCertificateHasBadDate,
        NSURLErrorServerCertificateNotYetValid,
      ]
      if certCodes.contains(ns.code) {
        return true
      }
    }
    let msg = error.localizedDescription.lowercased()
    return msg.contains("certificate") && (msg.contains("invalid") || msg.contains("untrusted"))
  }

  private static func deduplicated(_ items: [String]) -> [String] {
    var seen: Set<String> = []
    var out: [String] = []
    for item in items where !item.isEmpty {
      let key = item.lowercased()
      if seen.insert(key).inserted {
        out.append(item)
      }
    }
    return out
  }
}

// MARK: - Built-in ServiceDiscoveryProvider Implementations

public struct ImmichDiscoveryProvider: ServiceDiscoveryProvider {
  public let serviceType: DiscoveredServiceType = .immich
  public let bonjourTypes: [String] = ["_immich._tcp", "_http._tcp", "_https._tcp"]
  public let primaryPorts: [Int] = [2283, 443, 80]
  public let extendedPorts: [Int] = [3001, 8080, 8443]
  public let allowSelfSignedTLS: Bool

  public init(allowSelfSignedTLS: Bool = false) {
    self.allowSelfSignedTLS = allowSelfSignedTLS
  }

  public func probe(
    host: DiscoveryHostCandidate,
    openPorts: [Int],
    transport: any HTTPTransport,
    httpTimeout: TimeInterval
  ) async -> [DiscoveredService] {
    let preferredOrder = [2283, 443, 80, 3001, 8080, 8443]
    var orderedPorts = preferredOrder.filter { openPorts.contains($0) }
    for p in openPorts where !orderedPorts.contains(p) {
      orderedPorts.append(p)
    }

    var results: [DiscoveredService] = []
    var seenCanonical: Set<String> = []

    for port in orderedPorts {
      let candidateInput: String
      if port == 443 {
        candidateInput = "https://\(host.host)"
      } else if port == 80 {
        candidateInput = "http://\(host.host)"
      } else {
        candidateInput = "\(host.host):\(port)"
      }

      let probeResult = await ImmichEndpointProbe.probe(
        candidateInput,
        allowSelfSignedTLS: allowSelfSignedTLS,
        timeoutSeconds: httpTimeout,
        transport: transport
      )

      if probeResult.status == .verified, let resolved = probeResult.resolvedURL {
        let key = resolved.lowercased()
        guard seenCanonical.insert(key).inserted else { continue }
        let parsed = URL(string: resolved)
        results.append(
          DiscoveredService(
            serviceType: .immich,
            displayName: host.friendlyName ?? "Immich Server",
            canonicalURL: resolved,
            host: parsed?.host ?? host.host,
            port: parsed?.port ?? port,
            scheme: parsed?.scheme,
            version: probeResult.immichVersion,
            origin: host.origin,
            suggestedLabel: host.suggestedLabel,
            metadata: ["probeStatus": probeResult.status.rawValue]
          )
        )
      }
    }

    return results
  }
}

public struct SMBDiscoveryProvider: ServiceDiscoveryProvider {
  public let serviceType: DiscoveredServiceType = .smbShare
  public let bonjourTypes: [String] = ["_smb._tcp"]
  public let primaryPorts: [Int] = [445]
  public let extendedPorts: [Int] = []

  public init() {}

  public func probe(
    host: DiscoveryHostCandidate,
    openPorts: [Int],
    transport: any HTTPTransport,
    httpTimeout: TimeInterval
  ) async -> [DiscoveredService] {
    let matchesBonjour = host.bonjourServiceType == "_smb._tcp"
    guard matchesBonjour || openPorts.contains(445) else { return [] }
    let label = host.friendlyName ?? host.host
    return [
      DiscoveredService(
        serviceType: .smbShare,
        displayName: label,
        canonicalURL: "smb://\(host.host)",
        host: host.host,
        port: 445,
        scheme: "smb",
        version: nil,
        origin: host.origin,
        suggestedLabel: host.suggestedLabel
      )
    ]
  }
}

public struct NFSDiscoveryProvider: ServiceDiscoveryProvider {
  public let serviceType: DiscoveredServiceType = .nfsShare
  public let bonjourTypes: [String] = ["_nfs._tcp"]
  public let primaryPorts: [Int] = [2049]
  public let extendedPorts: [Int] = []

  public init() {}

  public func probe(
    host: DiscoveryHostCandidate,
    openPorts: [Int],
    transport: any HTTPTransport,
    httpTimeout: TimeInterval
  ) async -> [DiscoveredService] {
    let matchesBonjour = host.bonjourServiceType == "_nfs._tcp"
    guard matchesBonjour || openPorts.contains(2049) else { return [] }
    let label = host.friendlyName ?? host.host
    return [
      DiscoveredService(
        serviceType: .nfsShare,
        displayName: label,
        canonicalURL: "nfs://\(host.host)",
        host: host.host,
        port: 2049,
        scheme: "nfs",
        version: nil,
        origin: host.origin,
        suggestedLabel: host.suggestedLabel
      )
    ]
  }
}

public struct MinIODiscoveryProvider: ServiceDiscoveryProvider {
  public let serviceType: DiscoveredServiceType = .s3Compatible
  public let bonjourTypes: [String] = ["_s3._tcp"]
  public let primaryPorts: [Int] = [9000]
  public let extendedPorts: [Int] = [9001]

  public init() {}

  public func probe(
    host: DiscoveryHostCandidate,
    openPorts: [Int],
    transport: any HTTPTransport,
    httpTimeout: TimeInterval
  ) async -> [DiscoveredService] {
    let s3Ports = [9000, 9001].filter { openPorts.contains($0) }
    var out: [DiscoveredService] = []
    for port in s3Ports {
      for scheme in ["http", "https"] {
        let base = "\(scheme)://\(host.host):\(port)"
        guard let url = URL(string: "\(base)/minio/health/live") else { continue }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = httpTimeout
        if let resp = try? await transport.send(req), (200..<300).contains(resp.statusCode) {
          out.append(
            DiscoveredService(
              serviceType: .s3Compatible,
              displayName: host.friendlyName ?? "MinIO S3 Endpoint",
              canonicalURL: base,
              host: host.host,
              port: port,
              scheme: scheme,
              version: nil,
              origin: host.origin,
              suggestedLabel: host.suggestedLabel
            )
          )
          break
        }
      }
    }
    return out
  }
}
