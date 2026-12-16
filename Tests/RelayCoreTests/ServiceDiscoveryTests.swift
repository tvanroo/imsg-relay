import Foundation
import Testing

@testable import RelayCore

private actor MockProbeHTTPTransport: HTTPTransport {
  enum ResponseRule: Sendable {
    case immich(version: (Int, Int, Int), redirectedURL: String? = nil)
    case minioHealth
    case htmlPage
    case selfSignedCertError
    case connectionFailed
  }

  private let rulesByBase: [String: ResponseRule]
  private(set) var sentAPIKeyHeaderCount = 0
  private(set) var requestedURLs: [String] = []

  init(rulesByBase: [String: ResponseRule]) {
    self.rulesByBase = rulesByBase
  }

  func send(_ request: URLRequest) async throws -> HTTPResponseData {
    if request.value(forHTTPHeaderField: "x-api-key") != nil {
      sentAPIKeyHeaderCount += 1
    }
    guard let url = request.url else {
      throw URLError(.badURL)
    }
    requestedURLs.append(url.absoluteString)

    let path = url.path
    var base = "\(url.scheme ?? "http")://\(url.host ?? "")"
    if let port = url.port {
      base += ":\(port)"
    }

    // Also match subpath like /immich if present
    let matchingBase: String? = {
      if path.hasPrefix("/immich/") && rulesByBase["\(base)/immich"] != nil {
        return "\(base)/immich"
      }
      if rulesByBase[base] != nil {
        return base
      }
      return nil
    }()

    guard let key = matchingBase, let rule = rulesByBase[key] else {
      throw URLError(.cannotConnectToHost)
    }

    switch rule {
    case .connectionFailed:
      throw URLError(.cannotConnectToHost)
    case .selfSignedCertError:
      throw URLError(.serverCertificateUntrusted)
    case .htmlPage:
      return HTTPResponseData(
        statusCode: 200,
        body: Data("<html><body>Router Admin</body></html>".utf8),
        finalURL: url
      )
    case .minioHealth:
      if path == "/minio/health/live" {
        return HTTPResponseData(statusCode: 200, body: Data(), finalURL: url)
      }
      return HTTPResponseData(statusCode: 404, body: Data(), finalURL: url)
    case .immich(let ver, let redirectedURL):
      let finalURL = redirectedURL.flatMap { URL(string: "\($0)\(path)") } ?? url
      if path.hasSuffix("/api/server/ping") {
        return HTTPResponseData(
          statusCode: 200,
          body: Data(#"{"res":"pong"}"#.utf8),
          finalURL: finalURL
        )
      }
      if path.hasSuffix("/api/server/version") {
        let json = #"{"major":\#(ver.0),"minor":\#(ver.1),"patch":\#(ver.2)}"#
        return HTTPResponseData(statusCode: 200, body: Data(json.utf8), finalURL: finalURL)
      }
      return HTTPResponseData(statusCode: 404, body: Data(), finalURL: finalURL)
    }
  }
}

private struct MockHostEnumerator: NetworkHostEnumerator {
  let result: NetworkHostEnumerationResult

  func enumerateHosts(
    options: DiscoveryScanOptions,
    bonjourTypes: [String]
  ) async -> NetworkHostEnumerationResult {
    NetworkHostEnumerationResult(
      lanHosts: options.includeLANSubnet ? result.lanHosts : [],
      tailscalePeers: options.includeTailscale ? result.tailscalePeers : [],
      bonjourCandidates: options.includeBonjour ? result.bonjourCandidates : [],
      notes: result.notes
    )
  }
}

private struct MockTCPProber: TCPPortProber {
  let openTargets: Set<HostPortTarget>

  func isPortOpen(host: String, port: Int, timeoutSeconds: TimeInterval) async -> Bool {
    openTargets.contains(HostPortTarget(host: host, port: port))
  }
}

@Suite("Service Discovery & Smart Immich Probe Tests")
struct ServiceDiscoveryTests {
  @Test("ImmichEndpointProbe resolves bare IPs, non-standard ports, and redirects without API key")
  func endpointProbeResolutionAndNoAPIKey() async {
    let transport = MockProbeHTTPTransport(rulesByBase: [
      "http://192.0.2.10:2283": .immich(version: (1, 132, 1)),
      "http://192.0.2.20:3001": .immich(version: (1, 131, 0)),
      "https://photos.example.com:8443": .immich(version: (1, 132, 0)),
      "http://proxy.example.com": .immich(
        version: (1, 132, 2),
        redirectedURL: "https://proxy.example.com"
      ),
      "https://proxy.example.com": .immich(version: (1, 132, 2)),
      "http://router.local:2283": .htmlPage,
      "http://router.local": .htmlPage,
    ])

    let bareIP = await ImmichEndpointProbe.probe("192.0.2.10", transport: transport)
    #expect(bareIP.status == .verified)
    #expect(bareIP.resolvedURL == "http://192.0.2.10:2283")
    #expect(bareIP.immichVersion == "v1.132.1")

    let customHTTPPort = await ImmichEndpointProbe.probe("192.0.2.20:3001", transport: transport)
    #expect(customHTTPPort.status == .verified)
    #expect(customHTTPPort.resolvedURL == "http://192.0.2.20:3001")
    #expect(customHTTPPort.immichVersion == "v1.131.0")

    let customHTTPSPort = await ImmichEndpointProbe.probe(
      "photos.example.com:8443", transport: transport)
    #expect(customHTTPSPort.status == .verified)
    #expect(customHTTPSPort.resolvedURL == "https://photos.example.com:8443")

    let redirected = await ImmichEndpointProbe.probe(
      "http://proxy.example.com", transport: transport)
    #expect(redirected.status == .verified)
    #expect(redirected.resolvedURL == "https://proxy.example.com")

    let nonImmich = await ImmichEndpointProbe.probe("router.local", transport: transport)
    #expect(nonImmich.status == .unreachable)

    // Security invariant: unauthenticated probe never sends x-api-key
    #expect(await transport.sentAPIKeyHeaderCount == 0)
  }

  @Test("ImmichEndpointProbe never silently downgrades explicit HTTPS and flags self-signed TLS")
  func explicitHTTPSNoSilentDowngradeAndSelfSignedTLS() async {
    let transport = MockProbeHTTPTransport(rulesByBase: [
      "https://192.0.2.10:2283": .connectionFailed,
      "http://192.0.2.10:2283": .immich(version: (1, 132, 1)),
      "https://192.0.2.50:8443": .selfSignedCertError,
      "http://192.0.2.50:8443": .immich(version: (1, 132, 1)),
    ])

    let downgradeCheck = await ImmichEndpointProbe.probe(
      "https://192.0.2.10:2283", transport: transport)
    #expect(downgradeCheck.status == .suggestedAlternative)
    #expect(downgradeCheck.resolvedURL == "http://192.0.2.10:2283")
    #expect(downgradeCheck.immichVersion == "v1.132.1")

    let selfSignedCheck = await ImmichEndpointProbe.probe(
      "https://192.0.2.50:8443", transport: transport)
    #expect(selfSignedCheck.status == .selfSignedTLS)
    #expect(selfSignedCheck.resolvedURL == "https://192.0.2.50:8443")

    // With allowSelfSignedTLS simulated via trusting transport, verification succeeds
    let trustingTransport = MockProbeHTTPTransport(rulesByBase: [
      "https://192.0.2.50:8443": .immich(version: (1, 132, 1))
    ])
    let trustedCheck = await ImmichEndpointProbe.probe(
      "https://192.0.2.50:8443",
      allowSelfSignedTLS: true,
      transport: trustingTransport
    )
    #expect(trustedCheck.status == .verified)
    #expect(trustedCheck.resolvedURL == "https://192.0.2.50:8443")
  }

  @Test("ServiceDiscoveryEngine discovers multi-service stack, filters by type, and sorts origins")
  func multiProviderDiscoveryAndFiltering() async {
    let hosts = NetworkHostEnumerationResult(
      lanHosts: [
        DiscoveryHostCandidate(host: "192.0.2.10", origin: .lanScan, suggestedLabel: "LAN"),
        DiscoveryHostCandidate(host: "192.0.2.11", origin: .lanScan, suggestedLabel: "LAN"),
        DiscoveryHostCandidate(host: "192.0.2.99", origin: .lanScan, suggestedLabel: "LAN"),
      ],
      tailscalePeers: [
        DiscoveryHostCandidate(
          host: "100.64.0.10",
          origin: .tailscale,
          suggestedLabel: "Tailscale (photos)",
          friendlyName: "photos"
        )
      ],
      bonjourCandidates: [
        DiscoveryHostCandidate(
          host: "nas.local",
          origin: .bonjour,
          suggestedLabel: "Bonjour (MediaNAS)",
          advertisedPort: 445,
          bonjourServiceType: "_smb._tcp",
          friendlyName: "MediaNAS"
        )
      ]
    )

    let openPorts: Set<HostPortTarget> = [
      HostPortTarget(host: "192.0.2.10", port: 2283),
      HostPortTarget(host: "192.0.2.10", port: 9000),
      HostPortTarget(host: "192.0.2.11", port: 2049),
      HostPortTarget(host: "192.0.2.99", port: 80),  // non-Immich HTTP page
      HostPortTarget(host: "100.64.0.10", port: 2283),
    ]

    let transport = MockProbeHTTPTransport(rulesByBase: [
      "http://192.0.2.10:2283": .immich(version: (1, 132, 1)),
      "http://192.0.2.10:9000": .minioHealth,
      "http://192.0.2.99": .htmlPage,
      "http://100.64.0.10:2283": .immich(version: (1, 132, 1)),
    ])

    let engine = ServiceDiscoveryEngine(
      providers: ServiceDiscoveryEngine.defaultProviders(),
      enumerator: MockHostEnumerator(result: hosts),
      tcpProber: MockTCPProber(openTargets: openPorts),
      transportFactory: { _ in transport }
    )

    // Full multi-service scan
    let allResult = await engine.scan(options: DiscoveryScanOptions())
    #expect(allResult.scannedLANHosts == 3)
    #expect(allResult.scannedTailscalePeers == 1)
    #expect(allResult.bonjourCandidates == 1)
    #expect(allResult.services.count == 5)

    // Non-Immich router page on 192.0.2.99:80 must be filtered out
    #expect(!allResult.services.contains { $0.host == "192.0.2.99" })

    // Verify expected service types and ordering (LAN -> Bonjour -> Tailscale)
    #expect(allResult.services[0].origin == .lanScan)
    #expect(allResult.services[0].canonicalURL == "http://192.0.2.10:2283")
    #expect(allResult.services[0].version == "v1.132.1")
    #expect(allResult.services[1].serviceType == .nfsShare)
    #expect(allResult.services[1].canonicalURL == "nfs://192.0.2.11")
    #expect(allResult.services[2].serviceType == .s3Compatible)
    #expect(allResult.services[2].canonicalURL == "http://192.0.2.10:9000")
    #expect(allResult.services[3].origin == .bonjour)
    #expect(allResult.services[3].canonicalURL == "smb://nas.local")
    #expect(allResult.services[4].origin == .tailscale)
    #expect(allResult.services[4].canonicalURL == "http://100.64.0.10:2283")

    // Filtered scan for Immich only
    let immichOnly = await engine.scan(options: DiscoveryScanOptions(serviceTypes: [.immich]))
    #expect(immichOnly.services.count == 2)
    #expect(immichOnly.services.allSatisfy { $0.serviceType == .immich })
  }

  @Test("DestinationConfig decodes legacy JSON safely when immichAllowSelfSignedTLS is omitted")
  func backwardCompatibleConfigDecoding() throws {
    let legacyJSON = Data(
      """
      {
        "id": "immich-legacy",
        "name": "Home Immich",
        "kind": "immich",
        "enabled": true,
        "immichEndpoints": [
          { "id": "ep-1", "label": "LAN", "shareURL": "http://192.0.2.10:2283", "mountOptions": "" }
        ]
      }
      """.utf8)
    let cfg = try JSONDecoder().decode(DestinationConfig.self, from: legacyJSON)
    #expect(cfg.immichAllowSelfSignedTLS == false)
    #expect(cfg.immichEndpoints.count == 1)
  }
}
