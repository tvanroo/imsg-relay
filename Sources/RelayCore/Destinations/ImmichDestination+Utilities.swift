import Foundation

extension ImmichDestination {
  public static func extractServerErrorMessage(from body: Data) -> String? {
    guard !body.isEmpty,
      let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
    else {
      return nil
    }
    if let s = obj["message"] as? String {
      let clean = s.trimmingCharacters(in: .whitespacesAndNewlines)
      return clean.isEmpty ? nil : clean
    }
    if let arr = obj["message"] as? [String], !arr.isEmpty {
      let joined = arr.joined(separator: "; ").trimmingCharacters(in: .whitespacesAndNewlines)
      return joined.isEmpty ? nil : joined
    }
    if let err = obj["error"] as? String {
      let clean = err.trimmingCharacters(in: .whitespacesAndNewlines)
      return clean.isEmpty ? nil : clean
    }
    return nil
  }

  public static func normalizeServerURL(_ raw: String) -> String {
    var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    while trimmed.hasSuffix("/") {
      trimmed.removeLast()
    }
    guard !trimmed.isEmpty else { return "" }
    let lower = trimmed.lowercased()
    if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
      return trimmed
    }

    let firstSlash = trimmed.firstIndex(of: "/")
    let hostPort = firstSlash.map { String(trimmed[..<$0]) } ?? trimmed
    let pathSuffix = firstSlash.map { String(trimmed[$0...]) } ?? ""

    if let colonIdx = hostPort.lastIndex(of: ":") {
      let portStr = String(hostPort[hostPort.index(after: colonIdx)...])
      if portStr == "443" || portStr == "8443" || portStr == "9443" {
        return "https://\(hostPort)\(pathSuffix)"
      }
      return "http://\(hostPort)\(pathSuffix)"
    }

    let hostLower = hostPort.lowercased()
    let isIPv4: Bool = {
      let octets = hostLower.split(separator: ".", omittingEmptySubsequences: false)
      guard octets.count == 4 else { return false }
      return octets.allSatisfy { part in
        guard let v = Int(part), v >= 0, v <= 255, String(v) == part else { return false }
        return true
      }
    }()

    if isIPv4 || hostLower == "localhost" || hostLower.hasSuffix(".local")
      || !hostLower.contains(".")
    {
      return "http://\(hostPort):2283\(pathSuffix)"
    }
    return "https://\(hostPort)\(pathSuffix)"
  }

  public static func buildEndpointURL(base: String, apiPath: String) -> URL? {
    var normalized = normalizeServerURL(base)
    while normalized.hasSuffix("/") {
      normalized.removeLast()
    }
    guard !normalized.isEmpty, URL(string: normalized)?.host != nil else { return nil }
    let apiRoot = normalized.hasSuffix("/api") ? normalized : "\(normalized)/api"
    let cleanPath = apiPath.hasPrefix("/") ? apiPath : "/\(apiPath)"
    return URL(string: apiRoot + cleanPath)
  }

  public static func pixelRect(from region: FaceRegion, imageWidth: Int, imageHeight: Int) -> (
    x1: Double, y1: Double, x2: Double, y2: Double
  ) {
    let w = Double(imageWidth)
    let h = Double(imageHeight)
    let bw = region.width * w
    let bh = region.height * h
    let x1 = max(0, min(w, region.centerX * w - bw / 2.0))
    let y1 = max(0, min(h, region.centerY * h - bh / 2.0))
    let x2 = max(x1, min(w, x1 + bw))
    let y2 = max(y1, min(h, y1 + bh))
    return (x1, y1, x2, y2)
  }

  public static func intersectionOverUnion(
    _ a: (x1: Double, y1: Double, x2: Double, y2: Double),
    x1 bx1: Double,
    y1 by1: Double,
    x2 bx2: Double,
    y2 by2: Double
  ) -> Double {
    let ix1 = max(a.x1, bx1)
    let iy1 = max(a.y1, by1)
    let ix2 = min(a.x2, bx2)
    let iy2 = min(a.y2, by2)
    let iw = max(0, ix2 - ix1)
    let ih = max(0, iy2 - iy1)
    let inter = iw * ih
    guard inter > 0 else { return 0 }
    let areaA = max(0, a.x2 - a.x1) * max(0, a.y2 - a.y1)
    let areaB = max(0, bx2 - bx1) * max(0, by2 - by1)
    let union = areaA + areaB - inter
    guard union > 0 else { return 0 }
    return inter / union
  }
}
