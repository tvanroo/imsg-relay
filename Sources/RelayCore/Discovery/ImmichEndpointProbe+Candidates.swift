import Foundation

extension ImmichEndpointProbe {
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
        let isLocal =
          isIPv4Literal(hostLower) || hostLower == "localhost"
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
        let isLocal =
          isIPv4Literal(hostLower) || hostLower == "localhost"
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
    let isLocalLike =
      isIPv4Literal(hostLower) || hostLower == "localhost"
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
