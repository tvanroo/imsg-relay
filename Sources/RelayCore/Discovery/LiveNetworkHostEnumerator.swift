import Foundation

#if os(macOS)
  import Darwin
  import os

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
  }

  extension LiveNetworkHostEnumerator {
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
  }

  extension LiveNetworkHostEnumerator {
    // MARK: - Tailscale Peer Enumeration

    private struct TailscaleStatusPayload: Decodable {
      struct Peer: Decodable {
        let hostName: String?
        let dnsName: String?
        let tailscaleIPs: [String]?
        let currentAddress: String?
        let online: Bool?

        private enum CodingKeys: String, CodingKey {
          case hostName = "HostName"
          case dnsName = "DNSName"
          case tailscaleIPs = "TailscaleIPs"
          case currentAddress = "CurAddr"
          case online = "Online"
        }
      }

      let backendState: String?
      let peers: [String: Peer]?

      private enum CodingKeys: String, CodingKey {
        case backendState = "BackendState"
        case peers = "Peer"
      }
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
      guard
        let binary = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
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

      if let state = payload.backendState, state.lowercased() != "running" {
        return ([], [], ["Tailscale backend is \(state)."])
      }

      var tsHosts: [DiscoveryHostCandidate] = []
      var lanHints: [DiscoveryHostCandidate] = []
      var seenTS: Set<String> = []
      var seenLAN: Set<String> = []

      for (_, peer) in payload.peers ?? [:] {
        guard peer.online ?? false else { continue }
        let cleanHost = peer.hostName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanDNS =
          peer.dnsName?.trimmingCharacters(in: CharacterSet(charactersIn: ". \t\n\r")) ?? ""
        let friendly = cleanHost.isEmpty ? (cleanDNS.isEmpty ? nil : cleanDNS) : cleanHost

        if let ipv4 = peer.tailscaleIPs?.first(where: { $0.contains(".") && !$0.contains(":") }),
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
        if let curAddr = peer.currentAddress, let colon = curAddr.firstIndex(of: ":") {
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
  }

  extension LiveNetworkHostEnumerator {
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
  }

#else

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
