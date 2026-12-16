import Foundation

#if os(macOS)
  import Darwin
  import Network
  import os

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

#else

  public struct LiveTCPPortProber: TCPPortProber {
    public init() {}

    public func isPortOpen(host: String, port: Int, timeoutSeconds: TimeInterval) async -> Bool {
      false
    }
  }

#endif
