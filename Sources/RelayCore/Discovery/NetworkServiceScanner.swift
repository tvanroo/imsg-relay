import Foundation

#if os(macOS)
  import Darwin
  import Network
  import os
#endif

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

// MARK: - Live macOS Implementations

#if os(macOS)

  public struct LiveTCPPortProber: TCPPortProber {
    private static let sharedQueue = DispatchQueue(
      label: "com.mac-relay.discovery.tcp",
      qos: .userInitiated,
      attributes: .concurrent
    )

    public init() {}

    public func isPortOpen(host: String, port: Int, timeoutSeconds: TimeInterval) async -> Bool {
      let open = await probeBatch(
        [HostPortTarget(host: host, port: port)],
        timeoutSeconds: timeoutSeconds
      )
      return !open.isEmpty
    }

    public func probeBatch(
      _ targets: [HostPortTarget],
      timeoutSeconds: TimeInterval
    ) async -> Set<HostPortTarget> {
      guard !targets.isEmpty else { return [] }
      let clampedTimeout = max(0.15, timeoutSeconds)

      var ipv4Targets: [HostPortTarget] = []
      var hostnameTargets: [HostPortTarget] = []
      for target in targets where target.port > 0 && target.port <= 65535 {
        if ImmichEndpointProbe.isIPv4Literal(target.host) {
          ipv4Targets.append(target)
        } else {
          hostnameTargets.append(target)
        }
      }

      var openSet: Set<HostPortTarget> = []

      // Fast multiplexed non-blocking POSIX poll() in chunks of 64 sockets for IPv4 literals
      if !ipv4Targets.isEmpty {
        let chunkSize = 64
        let chunks = stride(from: 0, to: ipv4Targets.count, by: chunkSize).map { idx in
          Array(ipv4Targets[idx..<min(idx + chunkSize, ipv4Targets.count)])
        }

        await withTaskGroup(of: Set<HostPortTarget>.self) { group in
          for chunk in chunks {
            group.addTask {
              await Self.pollIPv4Chunk(chunk, timeoutSeconds: clampedTimeout)
            }
          }
          for await batchOpen in group {
            openSet.formUnion(batchOpen)
          }
        }
      }

      // Fallback to NWConnection for Bonjour / DNS hostnames
      if !hostnameTargets.isEmpty {
        await withTaskGroup(of: HostPortTarget?.self) { group in
          for target in hostnameTargets {
            group.addTask {
              let ok = await Self.probeHostnameWithNWConnection(
                host: target.host,
                port: target.port,
                timeoutSeconds: clampedTimeout
              )
              return ok ? target : nil
            }
          }
          for await hit in group {
            if let hit {
              openSet.insert(hit)
            }
          }
        }
      }

      return openSet
    }

    private static func pollIPv4Chunk(
      _ targets: [HostPortTarget],
      timeoutSeconds: TimeInterval
    ) async -> Set<HostPortTarget> {
      await withCheckedContinuation { continuation in
        sharedQueue.async {
          struct PendingSocket {
            let fd: Int32
            let target: HostPortTarget
          }

          var openSet: Set<HostPortTarget> = []
          var pending: [PendingSocket] = []
          pending.reserveCapacity(targets.count)

          defer {
            for item in pending {
              Darwin.close(item.fd)
            }
          }

          for target in targets {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { continue }

            let flags = Darwin.fcntl(fd, F_GETFL, 0)
            if flags >= 0 {
              _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            }

            var sin = sockaddr_in()
            sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sin.sin_family = sa_family_t(AF_INET)
            sin.sin_port = UInt16(target.port).bigEndian

            let ptonOK = target.host.withCString { cstr in
              Darwin.inet_pton(AF_INET, cstr, &sin.sin_addr)
            }
            guard ptonOK == 1 else {
              Darwin.close(fd)
              continue
            }

            let connectRes = withUnsafePointer(to: &sin) { ptr in
              ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
              }
            }

            if connectRes == 0 {
              openSet.insert(target)
              Darwin.close(fd)
            } else if errno == EINPROGRESS {
              pending.append(PendingSocket(fd: fd, target: target))
            } else {
              Darwin.close(fd)
            }
          }

          let deadline = Date().addingTimeInterval(timeoutSeconds)
          while !pending.isEmpty {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { break }
            let timeoutMs = max(1, Int32((remaining * 1000.0).rounded(.up)))

            var pollFds = pending.map {
              pollfd(fd: $0.fd, events: Int16(POLLOUT), revents: 0)
            }
            let ready = Darwin.poll(&pollFds, nfds_t(pollFds.count), timeoutMs)
            if ready < 0 {
              if errno == EINTR { continue }
              break
            }
            if ready == 0 {
              break
            }

            var stillPending: [PendingSocket] = []
            stillPending.reserveCapacity(pending.count)

            for i in 0..<pending.count {
              let rev = pollFds[i].revents
              if rev == 0 {
                stillPending.append(pending[i])
                continue
              }

              let sock = pending[i]
              let hasErrorFlag = (rev & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0
              if !hasErrorFlag && (rev & Int16(POLLOUT)) != 0 {
                var soError: Int32 = 0
                var len = socklen_t(MemoryLayout<Int32>.size)
                if Darwin.getsockopt(sock.fd, SOL_SOCKET, SO_ERROR, &soError, &len) == 0,
                  soError == 0
                {
                  openSet.insert(sock.target)
                }
              }
              Darwin.close(sock.fd)
            }

            pending = stillPending
          }

          continuation.resume(returning: openSet)
        }
      }
    }

    private static func probeHostnameWithNWConnection(
      host: String,
      port: Int,
      timeoutSeconds: TimeInterval
    ) async -> Bool {
      guard port > 0, port <= 65535, let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
        return false
      }
      return await withCheckedContinuation { continuation in
        let finished = OSAllocatedUnfairLock(initialState: false)
        let connection = NWConnection(
          host: NWEndpoint.Host(host),
          port: nwPort,
          using: .tcp
        )

        @Sendable func finish(_ result: Bool) {
          let shouldResume = finished.withLock { already -> Bool in
            if already { return false }
            already = true
            return true
          }
          if shouldResume {
            connection.stateUpdateHandler = nil
            connection.cancel()
            continuation.resume(returning: result)
          }
        }

        connection.stateUpdateHandler = { state in
          switch state {
          case .ready:
            finish(true)
          case .failed, .cancelled:
            finish(false)
          default:
            break
          }
        }

        connection.start(queue: sharedQueue)
        sharedQueue.asyncAfter(deadline: .now() + timeoutSeconds) {
          finish(false)
        }
      }
    }
  }

  public struct LiveNetworkHostEnumerator: NetworkHostEnumerator {
    public init() {}

    public func enumerateHosts(
      options: DiscoveryScanOptions,
      bonjourTypes: [String]
    ) async -> NetworkHostEnumerationResult {
      async let lanTask: (hosts: [DiscoveryHostCandidate], notes: [String]) = {
        guard options.includeLANSubnet else { return ([], []) }
        let subnetRes = Self.enumerateRFC1918LANHosts(maxHosts: 512)
        let routedHints = Self.enumerateRoutedRFC1918Hints()
        var merged = subnetRes.hosts
        var seen = Set(merged.map { $0.host })
        for hint in routedHints where seen.insert(hint.host).inserted {
          merged.append(hint)
        }
        return (merged, subnetRes.notes)
      }()

      async let tailscaleTask:
        (
          tailscalePeers: [DiscoveryHostCandidate],
          lanHints: [DiscoveryHostCandidate],
          notes: [String]
        ) = {
          guard options.includeTailscale else { return ([], [], []) }
          return await Self.enumerateTailscalePeers()
        }()

      async let bonjourTask: [DiscoveryHostCandidate] = {
        guard options.includeBonjour && !bonjourTypes.isEmpty else { return [] }
        return await Self.enumerateBonjour(types: bonjourTypes)
      }()

      let lan = await lanTask
      let ts = await tailscaleTask
      let bonjour = await bonjourTask

      var mergedLAN = lan.hosts
      var seenLAN = Set(mergedLAN.map { $0.host })
      for extra in ts.lanHints where seenLAN.insert(extra.host).inserted {
        mergedLAN.append(extra)
      }

      return NetworkHostEnumerationResult(
        lanHosts: mergedLAN,
        tailscalePeers: ts.tailscalePeers,
        bonjourCandidates: bonjour,
        notes: lan.notes + ts.notes
      )
    }

    // MARK: - RFC1918 LAN Enumeration via getifaddrs + netstat/arp host hints

    private static func enumerateRFC1918LANHosts(maxHosts: Int) -> (
      hosts: [DiscoveryHostCandidate], notes: [String]
    ) {
      var ifaddrsPtr: UnsafeMutablePointer<ifaddrs>?
      guard getifaddrs(&ifaddrsPtr) == 0, let first = ifaddrsPtr else {
        return ([], ["Unable to inspect network interfaces for LAN scan."])
      }
      defer { freeifaddrs(ifaddrsPtr) }

      var subnetPrefixes: [UInt32] = []
      var seenPrefixes: Set<UInt32> = []
      var cursor: UnsafeMutablePointer<ifaddrs>? = first

      while let ptr = cursor {
        let addr = ptr.pointee
        cursor = addr.ifa_next

        let flags = Int32(addr.ifa_flags)
        let isUp = (flags & IFF_UP) != 0
        let isLoopback = (flags & IFF_LOOPBACK) != 0
        guard isUp, !isLoopback, let sa = addr.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET)
        else {
          continue
        }

        var sin = sockaddr_in()
        memcpy(&sin, sa, MemoryLayout<sockaddr_in>.size)
        let ip = UInt32(bigEndian: sin.sin_addr.s_addr)

        guard isRFC1918(ip) else { continue }
        let prefix24 = ip & 0xFFFF_FF00
        if seenPrefixes.insert(prefix24).inserted {
          subnetPrefixes.append(prefix24)
        }
      }

      guard !subnetPrefixes.isEmpty else {
        return ([], ["No active RFC1918 LAN IPv4 subnet found."])
      }

      var hosts: [DiscoveryHostCandidate] = []
      outer: for prefix in subnetPrefixes {
        for octet in UInt32(1)...UInt32(254) {
          if hosts.count >= maxHosts {
            break outer
          }
          let candidateIP = prefix | octet
          hosts.append(
            DiscoveryHostCandidate(
              host: ipv4String(candidateIP),
              origin: .lanScan,
              suggestedLabel: "LAN"
            )
          )
        }
      }
      return (hosts, [])
    }

    private static func enumerateRoutedRFC1918Hints() -> [DiscoveryHostCandidate] {
      var hints: [DiscoveryHostCandidate] = []
      var seen: Set<String> = []

      // Active host routes from routing table (captures routed VLAN / Tailscale subnet-router targets)
      if let netstatData = runCommandSyncWithTimeout(
        executablePath: "/usr/sbin/netstat",
        arguments: ["-rn", "-f", "inet"],
        timeoutSeconds: 1.0
      ),
        let text = String(data: netstatData, encoding: .utf8)
      {
        for line in text.split(separator: "\n") {
          let parts = line.split(whereSeparator: \.isWhitespace)
          guard let first = parts.first else { continue }
          let token = String(first)
          guard !token.contains("/"),
            let ipVal = parseRFC1918HostIPv4(token),
            seen.insert(token).inserted
          else { continue }
          _ = ipVal
          hints.append(
            DiscoveryHostCandidate(
              host: token,
              origin: .lanScan,
              suggestedLabel: "LAN"
            )
          )
        }
      }

      // Recent ARP neighbors
      if let arpData = runCommandSyncWithTimeout(
        executablePath: "/usr/sbin/arp",
        arguments: ["-an"],
        timeoutSeconds: 1.0
      ),
        let text = String(data: arpData, encoding: .utf8)
      {
        for line in text.split(separator: "\n") {
          guard let openParen = line.firstIndex(of: "("),
            let closeParen = line[openParen...].firstIndex(of: ")")
          else { continue }
          let ipStr = String(line[line.index(after: openParen)..<closeParen])
          guard parseRFC1918HostIPv4(ipStr) != nil, seen.insert(ipStr).inserted else { continue }
          hints.append(
            DiscoveryHostCandidate(
              host: ipStr,
              origin: .lanScan,
              suggestedLabel: "LAN"
            )
          )
        }
      }

      return hints
    }

    private static func parseRFC1918HostIPv4(_ s: String) -> UInt32? {
      let octets = s.split(separator: ".", omittingEmptySubsequences: false)
      guard octets.count == 4 else { return nil }
      var vals: [UInt32] = []
      vals.reserveCapacity(4)
      for part in octets {
        guard let v = UInt32(part), v <= 255, String(v) == part else { return nil }
        vals.append(v)
      }
      // Skip network (.0) and broadcast (.255) addresses
      if vals[3] == 0 || vals[3] == 255 { return nil }
      let ip = (vals[0] << 24) | (vals[1] << 16) | (vals[2] << 8) | vals[3]
      guard isRFC1918(ip) else { return nil }
      return ip
    }

    private static func isRFC1918(_ ip: UInt32) -> Bool {
      if (ip & 0xFF00_0000) == 0x0A00_0000 { return true }
      if (ip & 0xFFF0_0000) == 0xAC10_0000 { return true }
      if (ip & 0xFFFF_0000) == 0xC0A8_0000 { return true }
      return false
    }

    private static func ipv4String(_ ip: UInt32) -> String {
      "\((ip >> 24) & 0xFF).\((ip >> 16) & 0xFF).\((ip >> 8) & 0xFF).\(ip & 0xFF)"
    }

    // MARK: - Tailscale Peer Enumeration

    private struct TailscaleStatusPayload: Decodable {
      struct Peer: Decodable {
        let HostName: String?
        let DNSName: String?
        let TailscaleIPs: [String]?
        let CurAddr: String?
        let Online: Bool?
      }
      let BackendState: String?
      let Peer: [String: Peer]?
    }

    private static func enumerateTailscalePeers() async -> (
      tailscalePeers: [DiscoveryHostCandidate],
      lanHints: [DiscoveryHostCandidate],
      notes: [String]
    ) {
      let candidates = [
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        "/opt/homebrew/bin/tailscale",
        "/usr/local/bin/tailscale",
      ]
      guard let binary = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
      else {
        return ([], [], ["Tailscale CLI not detected; skipped Tailscale peer lookup."])
      }

      let data: Data? = await runSubprocessWithTimeout(
        executablePath: binary,
        arguments: ["status", "--json"],
        timeoutSeconds: 3.0
      )
      guard let data, !data.isEmpty,
        let payload = try? JSONDecoder().decode(TailscaleStatusPayload.self, from: data)
      else {
        return ([], [], ["Tailscale status unavailable (not running or timed out)."])
      }

      if let state = payload.BackendState, state.lowercased() != "running" {
        return ([], [], ["Tailscale backend is \(state)."])
      }

      var tsHosts: [DiscoveryHostCandidate] = []
      var lanHints: [DiscoveryHostCandidate] = []
      var seenTS: Set<String> = []
      var seenLAN: Set<String> = []

      for (_, peer) in payload.Peer ?? [:] {
        guard peer.Online ?? false else { continue }
        let cleanHost = peer.HostName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanDNS =
          peer.DNSName?.trimmingCharacters(in: CharacterSet(charactersIn: ". \t\n\r")) ?? ""
        let friendly = cleanHost.isEmpty ? (cleanDNS.isEmpty ? nil : cleanDNS) : cleanHost

        if let ipv4 = peer.TailscaleIPs?.first(where: { $0.contains(".") && !$0.contains(":") }),
          seenTS.insert(ipv4).inserted
        {
          let label = friendly.map { "Tailscale (\($0))" } ?? "Tailscale"
          tsHosts.append(
            DiscoveryHostCandidate(
              host: ipv4,
              origin: .tailscale,
              suggestedLabel: label,
              friendlyName: friendly
            )
          )
        }

        // Direct peer private LAN endpoint if Tailscale knows its direct RFC1918 CurAddr
        if let curAddr = peer.CurAddr, let colon = curAddr.firstIndex(of: ":") {
          let rawIP = String(curAddr[..<colon])
          if parseRFC1918HostIPv4(rawIP) != nil, seenLAN.insert(rawIP).inserted {
            let lanLabel = friendly.map { "LAN (\($0))" } ?? "LAN"
            lanHints.append(
              DiscoveryHostCandidate(
                host: rawIP,
                origin: .lanScan,
                suggestedLabel: lanLabel,
                friendlyName: friendly
              )
            )
          }
        }
      }
      return (tsHosts, lanHints, [])
    }

    private static func runCommandSyncWithTimeout(
      executablePath: String,
      arguments: [String],
      timeoutSeconds: TimeInterval
    ) -> Data? {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: executablePath)
      process.arguments = arguments
      let outPipe = Pipe()
      let errPipe = Pipe()
      process.standardOutput = outPipe
      process.standardError = errPipe

      do {
        try process.run()
      } catch {
        return nil
      }

      let outBox = OSAllocatedUnfairLock<Data>(initialState: Data())
      let group = DispatchGroup()
      group.enter()
      DispatchQueue.global(qos: .userInitiated).async {
        let d = outPipe.fileHandleForReading.readDataToEndOfFile()
        outBox.withLock { $0 = d }
        group.leave()
      }
      DispatchQueue.global(qos: .userInitiated).async {
        _ = errPipe.fileHandleForReading.readDataToEndOfFile()
      }

      let exitGroup = DispatchGroup()
      exitGroup.enter()
      DispatchQueue.global(qos: .userInitiated).async {
        process.waitUntilExit()
        exitGroup.leave()
      }

      if exitGroup.wait(timeout: .now() + timeoutSeconds) == .timedOut {
        if process.isRunning { process.terminate() }
        return nil
      }
      _ = group.wait(timeout: .now() + 0.5)
      guard process.terminationStatus == 0 else { return nil }
      return outBox.withLock { $0 }
    }

    private static func runSubprocessWithTimeout(
      executablePath: String,
      arguments: [String],
      timeoutSeconds: TimeInterval
    ) async -> Data? {
      await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
          let process = Process()
          process.executableURL = URL(fileURLWithPath: executablePath)
          process.arguments = arguments
          let outPipe = Pipe()
          let errPipe = Pipe()
          process.standardOutput = outPipe
          process.standardError = errPipe

          do {
            try process.run()
          } catch {
            continuation.resume(returning: nil)
            return
          }

          // Drain stdout & stderr concurrently BEFORE waiting for exit to prevent >64KB pipe buffer deadlocks.
          let stdoutData = OSAllocatedUnfairLock<Data>(initialState: Data())
          let readGroup = DispatchGroup()

          readGroup.enter()
          DispatchQueue.global(qos: .userInitiated).async {
            let d = outPipe.fileHandleForReading.readDataToEndOfFile()
            stdoutData.withLock { $0 = d }
            readGroup.leave()
          }

          readGroup.enter()
          DispatchQueue.global(qos: .userInitiated).async {
            _ = errPipe.fileHandleForReading.readDataToEndOfFile()
            readGroup.leave()
          }

          let exitGroup = DispatchGroup()
          exitGroup.enter()
          DispatchQueue.global(qos: .userInitiated).async {
            process.waitUntilExit()
            exitGroup.leave()
          }

          if exitGroup.wait(timeout: .now() + timeoutSeconds) == .timedOut {
            if process.isRunning {
              process.terminate()
            }
            continuation.resume(returning: nil)
            return
          }

          _ = readGroup.wait(timeout: .now() + 0.5)
          guard process.terminationStatus == 0 else {
            continuation.resume(returning: nil)
            return
          }
          continuation.resume(returning: stdoutData.withLock { $0 })
        }
      }
    }

    // MARK: - Bonjour Discovery via NWBrowser

    private static func enumerateBonjour(types: [String]) async -> [DiscoveryHostCandidate] {
      let uniqueTypes = Array(Set(types))
      var collected: [DiscoveryHostCandidate] = []

      await withTaskGroup(of: [(serviceName: String, type: String, endpoint: NWEndpoint)].self) {
        group in
        for svcType in uniqueTypes {
          group.addTask {
            await browseSingleBonjourType(svcType, timeoutSeconds: 0.85)
          }
        }

        var rawEndpoints: [(serviceName: String, type: String, endpoint: NWEndpoint)] = []
        for await batch in group {
          rawEndpoints.append(contentsOf: batch)
        }

        let capped = Array(rawEndpoints.prefix(24))
        await withTaskGroup(of: DiscoveryHostCandidate?.self) { resolveGroup in
          for item in capped {
            resolveGroup.addTask {
              await resolveBonjourEndpoint(
                serviceName: item.serviceName,
                type: item.type,
                endpoint: item.endpoint,
                timeoutSeconds: 0.65
              )
            }
          }
          for await candidate in resolveGroup {
            if let candidate {
              collected.append(candidate)
            }
          }
        }
      }

      return collected
    }

    private static func browseSingleBonjourType(
      _ type: String,
      timeoutSeconds: TimeInterval
    ) async -> [(serviceName: String, type: String, endpoint: NWEndpoint)] {
      await withCheckedContinuation { continuation in
        let done = OSAllocatedUnfairLock(initialState: false)
        let items = OSAllocatedUnfairLock(
          initialState: [(serviceName: String, type: String, endpoint: NWEndpoint)]()
        )
        let queue = DispatchQueue(label: "com.mac-relay.discovery.bonjour.\(type)")
        let browser = NWBrowser(
          for: .bonjour(type: type, domain: "local."),
          using: NWParameters()
        )

        @Sendable func finish() {
          let shouldResume = done.withLock { already -> Bool in
            if already { return false }
            already = true
            return true
          }
          guard shouldResume else { return }
          browser.stateUpdateHandler = nil
          browser.browseResultsChangedHandler = nil
          browser.cancel()
          let snapshot = items.withLock { $0 }
          continuation.resume(returning: snapshot)
        }

        browser.browseResultsChangedHandler = { results, _ in
          items.withLock { list in
            for res in results {
              if case .service(let name, let svcType, _, _) = res.endpoint {
                if !list.contains(where: { $0.serviceName == name && $0.type == svcType }) {
                  list.append((name, svcType, res.endpoint))
                }
              }
            }
          }
        }

        browser.stateUpdateHandler = { state in
          if case .failed = state {
            finish()
          }
        }

        browser.start(queue: queue)
        queue.asyncAfter(deadline: .now() + timeoutSeconds) {
          finish()
        }
      }
    }

    private static func resolveBonjourEndpoint(
      serviceName: String,
      type: String,
      endpoint: NWEndpoint,
      timeoutSeconds: TimeInterval
    ) async -> DiscoveryHostCandidate? {
      await withCheckedContinuation { continuation in
        let done = OSAllocatedUnfairLock(initialState: false)
        let queue = DispatchQueue(label: "com.mac-relay.discovery.bonjour.resolve")
        let conn = NWConnection(to: endpoint, using: .tcp)

        @Sendable func finish(_ result: DiscoveryHostCandidate?) {
          let shouldResume = done.withLock { already -> Bool in
            if already { return false }
            already = true
            return true
          }
          guard shouldResume else { return }
          conn.stateUpdateHandler = nil
          conn.cancel()
          continuation.resume(returning: result)
        }

        conn.stateUpdateHandler = { state in
          switch state {
          case .ready:
            if case .hostPort(let host, let port)? = conn.currentPath?.remoteEndpoint {
              let rawHost: String
              switch host {
              case .ipv4(let addr):
                rawHost = stripScopeID("\(addr)")
              case .ipv6:
                finish(nil)
                return
              case .name(let hostname, _):
                rawHost = hostname
              @unknown default:
                finish(nil)
                return
              }
              let cleanHost = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: ". \t\n\r"))
              guard !cleanHost.isEmpty else {
                finish(nil)
                return
              }
              finish(
                DiscoveryHostCandidate(
                  host: cleanHost,
                  origin: .bonjour,
                  suggestedLabel: "Bonjour (\(serviceName))",
                  advertisedPort: Int(port.rawValue),
                  bonjourServiceType: type,
                  friendlyName: serviceName
                )
              )
            } else {
              finish(nil)
            }
          case .failed, .cancelled:
            finish(nil)
          default:
            break
          }
        }

        conn.start(queue: queue)
        queue.asyncAfter(deadline: .now() + timeoutSeconds) {
          finish(nil)
        }
      }
    }

    private static func stripScopeID(_ ip: String) -> String {
      if let pct = ip.firstIndex(of: "%") {
        return String(ip[..<pct])
      }
      return ip
    }
  }

#else

  public struct LiveTCPPortProber: TCPPortProber {
    public init() {}

    public func isPortOpen(host: String, port: Int, timeoutSeconds: TimeInterval) async -> Bool {
      false
    }
  }

  public struct LiveNetworkHostEnumerator: NetworkHostEnumerator {
    public init() {}

    public func enumerateHosts(
      options: DiscoveryScanOptions,
      bonjourTypes: [String]
    ) async -> NetworkHostEnumerationResult {
      NetworkHostEnumerationResult(
        notes: ["LAN/Bonjour service discovery is only supported on macOS."]
      )
    }
  }

#endif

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
    for candidate in enumerated.lanHosts + enumerated.tailscalePeers + enumerated.bonjourCandidates {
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
