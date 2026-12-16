import Foundation

struct SafariItem: Sendable {
  let position: SafariPosition
  private let fingerprint: String
  private let title: String
  private let destination: SafariDestination?

  init(row: Int64, date: Date?, identity: String, title: String?, url: String?) {
    let raw = url ?? ""
    self.position = SafariPosition(row: row, time: date?.timeIntervalSinceReferenceDate)
    self.fingerprint = ReaderPrivacy.key(
      identity, raw, title ?? "", String(date?.timeIntervalSinceReferenceDate ?? -1))
    self.destination = SafariDestination(raw)
    let safe = ReaderPrivacy.clean(title ?? "").components(separatedBy: .controlCharacters).joined(
      separator: " ")
    // Safari sometimes stores the URL itself as a missing page title. Reject
    // URL-shaped strings before building searchable text, even in full mode.
    self.title =
      safe.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\?#=&%@")) == nil
        && safe.range(of: #"[A-Za-z0-9_-]{28,}"#, options: .regularExpression) == nil
      ? truncateUTF8OrChars(safe, maxCharacters: 160, maxUTF8Bytes: 512).text : ""
  }

  func record(_ store: SafariStore, full: Bool) -> NormalizedSourceRecord? {
    guard let destination else { return nil }
    let date = position.time.map(Date.init(timeIntervalSinceReferenceDate:))
    let category = store.kind.rawValue
    return NormalizedSourceRecord(
      source: .safari, rawRecordKey: "\(store.id):\(position.row):\(fingerprint)",
      timestamp: date, title: title.isEmpty ? destination.domain : title,
      snippet: "\(destination.domain) · \(category)", hasPreview: false, searchableFields: [],
      payload: .safari(
        kind: category, domain: destination.domain,
        sanitizedURL: full ? destination.sanitized : nil,
        lastVisitedAt: store.kind == .history ? date.map(MCPDateFormatting.iso8601UTC) : nil),
      resourceID: store.id)
  }
}

struct SafariDestination: Sendable {
  let domain: String
  let sanitized: String

  init?(_ raw: String) {
    guard raw.utf8.count <= 8192, !raw.contains("\\"),
      raw.rangeOfCharacter(from: .controlCharacters) == nil,
      let components = URLComponents(string: raw),
      let scheme = components.scheme?.lowercased(), ["https", "http"].contains(scheme),
      components.port == nil || components.port == (scheme == "https" ? 443 : 80),
      let domain = components.host?.lowercased(), domain.utf8.count <= 240,
      components.percentEncodedHost?.lowercased() == domain, ReaderPrivacy.clean(domain) == domain
    else { return nil }
    let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
    guard labels.count >= 2,
      labels.allSatisfy({ label in
        !label.isEmpty && label.count <= 26 && !label.hasPrefix("-") && !label.hasSuffix("-")
          && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
          && label.range(of: #"[0-9]{4,}"#, options: .regularExpression) == nil
      })
    else { return nil }
    self.domain = domain
    // Rebuild from positive allowlists rather than removing known parameter
    // names. Opaque, encoded, numeric and authentication paths lose the entire path.
    let origin = "\(scheme)://\(domain)"
    let path = components.percentEncodedPath
    let unsafeWords: Set<String> = [
      "access", "account", "activate", "api", "auth", "authenticate", "authorize", "callback",
      "code", "confirm", "credential", "exchange", "invite", "join", "key", "link", "login",
      "magic", "oauth", "otp", "password", "recover", "recovery", "redirect", "register",
      "reset", "secret", "session", "share", "signin", "sso", "ticket", "token", "verify",
      "verification", "validate", "unsubscribe",
    ]
    let pieces = path.split(separator: "/")
    let safe =
      path.utf8.count <= 512 && !path.contains("//") && pieces.count <= 8
      && pieces.allSatisfy { part in
        part.count <= 24 && !part.hasPrefix("-") && !part.hasSuffix("-")
          && part.utf8.allSatisfy { (97...122).contains($0) || $0 == 45 }
          && part.split(separator: "-").allSatisfy {
            !unsafeWords.contains(String($0)) && $0.count <= 16
          }
      }
    self.sanitized = safe ? origin + path : origin
  }
}
