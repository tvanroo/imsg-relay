import Foundation

struct SafariItem: Sendable {
  let position: SafariPosition
  private let fingerprint: String
  private let destination: SafariDestination?

  init(row: Int64, date: Date?, identity: String, title: String?, url: String?) {
    let raw = url ?? ""
    self.position = SafariPosition(row: row, time: date?.timeIntervalSinceReferenceDate)
    self.fingerprint = ReaderPrivacy.key(
      identity, raw, title ?? "", String(date?.timeIntervalSinceReferenceDate ?? -1))
    self.destination = SafariDestination(raw, title: title)
  }

  func record(_ store: SafariStore, full: Bool) -> NormalizedSourceRecord? {
    guard let destination else { return nil }
    let date = position.time.map(Date.init(timeIntervalSinceReferenceDate:))
    let category = store.kind.rawValue
    return NormalizedSourceRecord(
      source: .safari, rawRecordKey: "\(store.id):\(position.row):\(fingerprint)",
      timestamp: date, title: destination.title,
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
  let title: String

  private static let localSuffixes: Set<Substring> = [
    "arpa", "corp", "home", "internal", "intranet", "lan", "local", "localdomain", "localhost",
    "onion", "private",
  ]

  private static let credentialWords: Set<Substring> = [
    "accesstoken", "apikey", "authtoken", "bearer", "clientsecret", "credential", "credentials",
    "identitytoken", "idtoken",
    "magiclink", "otp", "passcode", "passkey", "passphrase", "password", "passwordreset",
    "pin", "pwd", "refreshtoken", "resetpassword", "secret", "sessionid", "sessiontoken", "token",
    "totp",
  ]

  init?(_ raw: String, title: String? = nil) {
    guard raw.utf8.count <= 8192, !raw.contains("\\"),
      raw.rangeOfCharacter(from: .controlCharacters) == nil,
      let components = URLComponents(string: raw),
      let scheme = components.scheme?.lowercased(), ["https", "http"].contains(scheme),
      components.port == nil || components.port == (scheme == "https" ? 443 : 80),
      let domain = components.host?.lowercased(), domain.utf8.count <= 240,
      components.percentEncodedHost?.lowercased() == domain, ReaderPrivacy.clean(domain) == domain
    else { return nil }
    let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
    // Numeric hosts (including abbreviated IPv4) and local network names
    // must not appear even as a domain-only result. Never resolve hosts.
    guard labels.count >= 2, let suffix = labels.last, suffix.count >= 2,
      suffix.allSatisfy(\.isLetter), !Self.localSuffixes.contains(suffix),
      labels.allSatisfy({ label in
        !label.isEmpty && label.count <= 26 && !label.hasPrefix("-") && !label.hasSuffix("-")
          && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
          && label.split(separator: "-").allSatisfy { !Self.credentialWords.contains($0) }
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
            !Self.credentialWords.contains($0) && !unsafeWords.contains(String($0))
              && $0.count <= 16
          }
      }
    // A title or slug can echo a stripped credential, query or fragment. Do
    // this check before matching, and never retain discarded URL components.
    var discarded = Set<Substring>()
    for field in [
      components.percentEncodedUser, components.percentEncodedPassword,
      components.percentEncodedQuery, components.percentEncodedFragment,
    ].compactMap({ $0 }) {
      discarded.formUnion(Self.words(field))
    }
    let keepPath = safe && Self.words(path).isDisjoint(with: discarded)
    self.sanitized = keepPath ? origin + path : origin
    if !keepPath { discarded.formUnion(Self.words(path)) }

    let candidate = title ?? ""
    let clean =
      candidate.utf8.count <= 8192
      ? ReaderPrivacy.clean(candidate).components(separatedBy: .controlCharacters).joined(
        separator: " ")
      : ""
    let titleWords = Self.words(clean)
    // A missing page title is sometimes replaced with the complete URL.
    if clean.isEmpty || clean.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\?#=&%@")) != nil
      || clean.range(of: #"[A-Za-z0-9_-]{28,}"#, options: .regularExpression) != nil
      || !titleWords.isDisjoint(with: Self.credentialWords)
      || !titleWords.isDisjoint(with: discarded)
    {
      self.title = domain
    } else {
      self.title = truncateUTF8OrChars(clean, maxCharacters: 160, maxUTF8Bytes: 512).text
    }
  }

  private static func words(_ component: String) -> Set<Substring> {
    var value = component
    for _ in 0..<3 where value.contains("%") {
      guard let decoded = value.removingPercentEncoding else { break }
      value = decoded
    }
    return Set(
      value.precomposedStringWithCompatibilityMapping.lowercased().split {
        !$0.isLetter && !$0.isNumber
      })
  }
}
