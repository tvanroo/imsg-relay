import Foundation

public struct HostPortTarget: Sendable, Hashable {
  public let host: String
  public let port: Int

  public init(host: String, port: Int) {
    self.host = host
    self.port = port
  }
}

public struct NetworkHostEnumerationResult: Sendable {
  public let lanHosts: [DiscoveryHostCandidate]
  public let tailscalePeers: [DiscoveryHostCandidate]
  public let bonjourCandidates: [DiscoveryHostCandidate]
  public let notes: [String]

  public init(
    lanHosts: [DiscoveryHostCandidate] = [],
    tailscalePeers: [DiscoveryHostCandidate] = [],
    bonjourCandidates: [DiscoveryHostCandidate] = [],
    notes: [String] = []
  ) {
    self.lanHosts = lanHosts
    self.tailscalePeers = tailscalePeers
    self.bonjourCandidates = bonjourCandidates
    self.notes = notes
  }
}

public protocol NetworkHostEnumerator: Sendable {
  func enumerateHosts(
    options: DiscoveryScanOptions,
    bonjourTypes: [String]
  ) async -> NetworkHostEnumerationResult
}

public protocol TCPPortProber: Sendable {
  func isPortOpen(host: String, port: Int, timeoutSeconds: TimeInterval) async -> Bool
  func probeBatch(_ targets: [HostPortTarget], timeoutSeconds: TimeInterval) async -> Set<
    HostPortTarget
  >
}

extension TCPPortProber {
  public func probeBatch(_ targets: [HostPortTarget], timeoutSeconds: TimeInterval) async -> Set<
    HostPortTarget
  > {
    var open: Set<HostPortTarget> = []
    await withTaskGroup(of: HostPortTarget?.self) { group in
      for target in targets {
        group.addTask {
          let ok = await isPortOpen(
            host: target.host,
            port: target.port,
            timeoutSeconds: timeoutSeconds
          )
          return ok ? target : nil
        }
      }
      for await hit in group {
        if let hit {
          open.insert(hit)
        }
      }
    }
    return open
  }
}

// MARK: - ServiceDiscoveryEngine

public struct ServiceDiscoveryEngine: Sendable {
  public let providers: [any ServiceDiscoveryProvider]
  private let enumerator: any NetworkHostEnumerator
  private let tcpProber: any TCPPortProber
  private let transportFactory: @Sendable (TimeInterval) -> any HTTPTransport

  public static func defaultProviders(allowSelfSignedTLS: Bool = false)
    -> [any ServiceDiscoveryProvider]
  {
    [
      ImmichDiscoveryProvider(allowSelfSignedTLS: allowSelfSignedTLS),
      SMBDiscoveryProvider(),
      NFSDiscoveryProvider(),
      MinIODiscoveryProvider(),
    ]
  }

  public init(
    providers: [any ServiceDiscoveryProvider] = ServiceDiscoveryEngine.defaultProviders(),
    enumerator: any NetworkHostEnumerator = LiveNetworkHostEnumerator(),
    tcpProber: any TCPPortProber = LiveTCPPortProber(),
    transportFactory: (@Sendable (TimeInterval) -> any HTTPTransport)? = nil
  ) {
    self.providers = providers
    self.enumerator = enumerator
    self.tcpProber = tcpProber
    self.transportFactory =
      transportFactory
      ?? { _ in
        URLSessionHTTPTransport(allowSelfSignedTLS: false)
      }
  }

  public func scan(options: DiscoveryScanOptions = DiscoveryScanOptions()) async
    -> DiscoveryScanResult
  {
    let start = Date()
    let activeProviders = providers.filter { options.serviceTypes.contains($0.serviceType) }
    guard !activeProviders.isEmpty else {
      return DiscoveryScanResult(
        services: [],
        scannedLANHosts: 0,
        scannedTailscalePeers: 0,
        bonjourCandidates: 0,
        durationSeconds: Date().timeIntervalSince(start),
        notes: ["No service types selected for discovery."]
      )
    }

    let bonjourTypes = Array(Set(activeProviders.flatMap(\.bonjourTypes)))
    let enumerated = await enumerator.enumerateHosts(
      options: options,
      bonjourTypes: bonjourTypes
    )

    // Combine all candidate hosts while keeping LAN / Tailscale / Bonjour origins distinct
    var combinedHosts: [DiscoveryHostCandidate] = []
    var seenHostKeys: Set<String> = []
    for candidate in enumerated.lanHosts + enumerated.tailscalePeers + enumerated.bonjourCandidates
    {
      let key =
        "\(candidate.origin.rawValue)|\(candidate.host.lowercased())|\(candidate.advertisedPort ?? 0)"
      if seenHostKeys.insert(key).inserted {
        combinedHosts.append(candidate)
      }
    }

    // Collect union of ports to check for non-advertised hosts
    var scanPorts: [Int] = []
    for p in activeProviders {
      scanPorts.append(contentsOf: p.primaryPorts)
      if options.includeExtendedPorts {
        scanPorts.append(contentsOf: p.extendedPorts)
      }
    }
    let uniqueScanPorts = Array(Set(scanPorts)).sorted()

    // Phase 1: Batch TCP open-port sweep (uses multiplexed non-blocking poll() on macOS)
    var targets: [HostPortTarget] = []
    var indexByTarget: [HostPortTarget: [Int]] = [:]
    targets.reserveCapacity(combinedHosts.count * max(1, uniqueScanPorts.count))

    for (idx, host) in combinedHosts.enumerated() {
      if let advPort = host.advertisedPort, advPort > 0 {
        let t = HostPortTarget(host: host.host, port: advPort)
        if indexByTarget[t] == nil { targets.append(t) }
        indexByTarget[t, default: []].append(idx)
      } else {
        for port in uniqueScanPorts {
          let t = HostPortTarget(host: host.host, port: port)
          if indexByTarget[t] == nil { targets.append(t) }
          indexByTarget[t, default: []].append(idx)
        }
      }
    }

    let openTargets = await tcpProber.probeBatch(
      targets,
      timeoutSeconds: options.tcpTimeoutSeconds
    )

    var openPortsByHostIndex: [Int: [Int]] = [:]
    for t in openTargets {
      for idx in indexByTarget[t] ?? [] {
        openPortsByHostIndex[idx, default: []].append(t.port)
      }
    }

    // Also include Bonjour SMB/NFS candidates directly if Bonjour already discovered them
    for (idx, host) in combinedHosts.enumerated() {
      if host.origin == .bonjour, let advPort = host.advertisedPort, advPort > 0 {
        if openPortsByHostIndex[idx, default: []].isEmpty,
          host.bonjourServiceType == "_smb._tcp" || host.bonjourServiceType == "_nfs._tcp"
        {
          openPortsByHostIndex[idx] = [advPort]
        }
      }
    }

    // Phase 2: Application-level HTTP/protocol verification on responsive hosts
    let responsiveIndices = openPortsByHostIndex.keys.sorted()
    let transport = transportFactory(options.httpTimeoutSeconds)
    let httpTimeout = options.httpTimeoutSeconds
    var rawServices: [DiscoveredService] = []

    await withTaskGroup(of: [DiscoveredService].self) { group in
      for idx in responsiveIndices {
        let host = combinedHosts[idx]
        let openPorts = openPortsByHostIndex[idx] ?? []
        group.addTask {
          var hostServices: [DiscoveredService] = []
          for provider in activeProviders {
            let matchingPorts = openPorts.filter { port in
              provider.primaryPorts.contains(port)
                || (options.includeExtendedPorts && provider.extendedPorts.contains(port))
                || host.advertisedPort == port
            }
            if matchingPorts.isEmpty && host.bonjourServiceType == nil {
              continue
            }
            let found = await provider.probe(
              host: host,
              openPorts: matchingPorts.isEmpty ? openPorts : matchingPorts,
              transport: transport,
              httpTimeout: httpTimeout
            )
            hostServices.append(contentsOf: found)
          }
          return hostServices
        }
      }

      for await batch in group {
        rawServices.append(contentsOf: batch)
      }
    }

    // Phase 3: Deduplicate and sort
    var bestByID: [String: DiscoveredService] = [:]
    for svc in rawServices {
      if let existing = bestByID[svc.id] {
        if (svc.version != nil && existing.version == nil)
          || (svc.origin.sortRank < existing.origin.sortRank && svc.version != nil)
        {
          bestByID[svc.id] = svc
        }
      } else {
        bestByID[svc.id] = svc
      }
    }

    let sorted = bestByID.values.sorted { a, b in
      if a.origin.sortRank != b.origin.sortRank {
        return a.origin.sortRank < b.origin.sortRank
      }
      if a.serviceType.rawValue != b.serviceType.rawValue {
        return a.serviceType.rawValue < b.serviceType.rawValue
      }
      return a.canonicalURL < b.canonicalURL
    }

    return DiscoveryScanResult(
      services: sorted,
      scannedLANHosts: enumerated.lanHosts.count,
      scannedTailscalePeers: enumerated.tailscalePeers.count,
      bonjourCandidates: enumerated.bonjourCandidates.count,
      durationSeconds: Date().timeIntervalSince(start),
      notes: enumerated.notes
    )
  }
}
