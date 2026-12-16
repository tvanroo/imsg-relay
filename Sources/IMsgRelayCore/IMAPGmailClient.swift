import Foundation

#if canImport(Network)
  import Network
#endif

public enum IMAPRelayError: Error, LocalizedError, Sendable {
  case unsupportedPlatform
  case missingCredentials
  case invalidConfiguration(String)
  case connectionFailed(String)
  case authenticationFailed(String)
  case commandFailed(command: String, response: String)
  case timeout

  public var errorDescription: String? {
    switch self {
    case .unsupportedPlatform:
      return "IMAP delivery is only supported on macOS."
    case .missingCredentials:
      return
        "Missing IMAP App Password. Open the account settings and enter your Google App Password."
    case .invalidConfiguration(let detail):
      return "Invalid IMAP configuration: \(detail)"
    case .connectionFailed(let detail):
      return "Could not connect to IMAP server: \(detail)"
    case .authenticationFailed:
      return signInGuidance(accountType: nil)
    case .commandFailed(let command, let response):
      return "IMAP \(command) failed: \(response)"
    case .timeout:
      return "IMAP server timed out. Check your internet connection and IMAP host/port."
    }
  }

  /// Treat the server reply as private. Only recognized recovery actions reach the UI.
  public func signInGuidance(accountType: GoogleAccountType?) -> String {
    guard case .authenticationFailed(let detail) = self else { return localizedDescription }
    let reason = detail.lowercased()
    if reason.contains("imap disabled") || reason.contains("imap is disabled")
      || reason.contains("imap access is disabled") || reason.contains("imap access disabled")
      || reason.contains("imap access is not allowed")
    {
      switch accountType {
      case .workspace:
        return
          "IMAP access is blocked. Ask your Workspace administrator to allow IMAP or switch to the Gmail API."
      case .personal:
        return
          "Gmail blocked IMAP access. Sign in to Gmail in a browser to check your account, then try again."
      case nil:
        return "IMAP access is blocked. Check your mail provider’s settings."
      }
    }
    if reason.contains("web login") || reason.contains("webloginrequired")
      || reason.contains("log in via your web browser")
    {
      return
        "Open Gmail in a browser for this account, complete the sign-in check, then check IMAP again."
    }
    switch accountType {
    case .personal:
      return
        "Check the full Gmail address above for typos. Then verify the 16-character app password belongs to that account."
    case .workspace:
      return
        "Check the full work or school email and app password. If sign-in still fails, ask your Workspace administrator about IMAP access."
    case nil:
      return "IMAP sign-in failed. Check the email address and password for this mail server."
    }
  }
}

/// Manages macOS Keychain persistence for IMAP App Passwords (per-account namespace).
public struct IMAPCredentialStore: Sendable {
  public static let passwordAccountKey = "imap-app-password"

  private let secretStore: any SecretStoring

  public init(secretStore: any SecretStoring = KeychainStore()) {
    self.secretStore = secretStore
  }

  public init(namespace: String) {
    self.secretStore = KeychainStore(service: namespace)
  }

  public func saveAppPassword(_ rawPassword: String) throws {
    let normalized = IMAPGmailClient.normalizeAppPassword(rawPassword)
    guard !normalized.isEmpty else {
      throw IMAPRelayError.missingCredentials
    }
    try secretStore.saveSecret(Data(normalized.utf8), account: Self.passwordAccountKey)
  }

  public func loadAppPassword() throws -> String {
    guard let data = try secretStore.loadSecret(account: Self.passwordAccountKey),
      let raw = String(data: data, encoding: .utf8)
    else {
      throw IMAPRelayError.missingCredentials
    }
    let normalized = IMAPGmailClient.normalizeAppPassword(raw)
    guard !normalized.isEmpty else {
      throw IMAPRelayError.missingCredentials
    }
    return normalized
  }

  public func hasAppPassword() -> Bool {
    (try? loadAppPassword()) != nil
  }

  public func deleteAppPassword() {
    try? secretStore.deleteSecret(account: Self.passwordAccountKey)
  }
}

/// Zero-OAuth, zero-CASA `GmailAPIClient` backed by RFC-3501 TLS IMAP `APPEND`
/// (`imap.gmail.com:993` with a 16-character Google App Password, or any standard IMAP server).
public actor IMAPGmailClient: GmailAPIClient {
  public static let defaultGmailHost = "imap.gmail.com"
  public static let defaultIMAPPort = 993

  private let host: String
  private let port: Int
  private let email: String
  private let credentialStore: IMAPCredentialStore
  private let markAsRead: Bool
  private let beforeInsert: (@Sendable () async throws -> Void)?
  private var createdLabels: Set<String> = []

  public init(
    host: String = IMAPGmailClient.defaultGmailHost,
    port: Int = IMAPGmailClient.defaultIMAPPort,
    email: String,
    credentialStore: IMAPCredentialStore,
    markAsRead: Bool = true,
    beforeInsert: (@Sendable () async throws -> Void)? = nil
  ) {
    self.beforeInsert = beforeInsert
    let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
    self.host = trimmedHost.isEmpty ? Self.defaultGmailHost : trimmedHost
    self.port = (1...65535).contains(port) ? port : Self.defaultIMAPPort
    self.email = email.trimmingCharacters(in: .whitespacesAndNewlines)
    self.credentialStore = credentialStore
    self.markAsRead = markAsRead
  }

  /// Verifies TLS connectivity and IMAP `LOGIN` credentials (used during account setup).
  public func testConnection(overridePassword: String? = nil) async throws {
    let password: String
    if let overridePassword, !Self.normalizeAppPassword(overridePassword).isEmpty {
      password = Self.normalizeAppPassword(overridePassword)
    } else {
      password = try credentialStore.loadAppPassword()
    }
    try await withAuthenticatedSession(password: password) { session in
      let response = try await session.sendCommand("NOOP")
      guard response.ok else {
        throw IMAPRelayError.commandFailed(
          command: "NOOP", response: "The server declined the mailbox check.")
      }
    }
  }

  public func ensureLabels(names: [String], clientID: String) async throws -> [String: String] {
    let unique = Array(
      Set(names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
    ).sorted { $0.count < $1.count }

    let missing = unique.filter { !createdLabels.contains($0) }
    if !missing.isEmpty {
      let password = try credentialStore.loadAppPassword()
      try await withAuthenticatedSession(password: password) { session in
        for name in missing {
          let cmd = "CREATE \(Self.quotedMailbox(name))"
          let resp = try await session.sendCommand(cmd, allowFailureTokens: ["ALREADYEXISTS"])
          if !resp.ok && !resp.fullText.uppercased().contains("ALREADYEXISTS") {
            throw IMAPRelayError.commandFailed(command: "CREATE \(name)", response: resp.statusLine)
          }
          createdLabels.insert(name)
        }
      }
    }

    var map: [String: String] = [:]
    for name in unique {
      map[name] = name
    }
    return map
  }

  public func importMessage(
    rawMime: Data,
    labelIDs: [String],
    threadID: String?,
    clientID: String
  ) async throws -> GmailImportResult {
    let password = try credentialStore.loadAppPassword()
    let labels =
      labelIDs
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    let primaryMailbox = labels.first ?? "iMessage"
    let extraLabels = Array(labels.dropFirst())

    let crlfMime = Self.ensureCRLF(rawMime)
    let flags = markAsRead ? "(\\Seen)" : "()"
    let dateClause = Self.formatIMAPInternalDate(from: crlfMime).map { " \"\($0)\"" } ?? ""

    return try await withAuthenticatedSession(password: password) { session in
      // Ensure target mailbox exists before APPEND if not yet cached.
      if !createdLabels.contains(primaryMailbox) {
        let createResp = try await session.sendCommand(
          "CREATE \(Self.quotedMailbox(primaryMailbox))",
          allowFailureTokens: ["ALREADYEXISTS"]
        )
        if createResp.ok || createResp.fullText.uppercased().contains("ALREADYEXISTS") {
          createdLabels.insert(primaryMailbox)
        }
      }

      let appendCmd =
        "APPEND \(Self.quotedMailbox(primaryMailbox)) \(flags)\(dateClause) {\(crlfMime.count)}"
      let appendResp = try await session.sendAppendCommand(
        appendCmd, literal: crlfMime, beforeInsert: beforeInsert)
      guard appendResp.ok else {
        throw IMAPRelayError.commandFailed(command: "APPEND", response: appendResp.statusLine)
      }

      let uid = Self.parseAppendUID(from: appendResp.fullText) ?? UUID().uuidString.lowercased()

      // Apply any additional labels (e.g. iMessage/SMS, iMessage/Group) via UID COPY
      // so Gmail attaches all labels to the single message without duplicating it.
      if !extraLabels.isEmpty, let numericUID = Self.parseAppendUID(from: appendResp.fullText) {
        let selResp = try await session.sendCommand(
          "SELECT \(Self.quotedMailbox(primaryMailbox))")
        if selResp.ok {
          for sublabel in extraLabels {
            if !createdLabels.contains(sublabel) {
              _ = try? await session.sendCommand(
                "CREATE \(Self.quotedMailbox(sublabel))",
                allowFailureTokens: ["ALREADYEXISTS"]
              )
              createdLabels.insert(sublabel)
            }
            _ = try? await session.sendCommand(
              "UID COPY \(numericUID) \(Self.quotedMailbox(sublabel))")
          }
        }
      }

      return GmailImportResult(
        messageID: "imap-\(uid)",
        threadID: threadID ?? "imap-thread-\(uid)"
      )
    }
  }

  // MARK: - Pure Helpers (Deterministic & Unit-Testable)

  /// Strips spaces/newlines from Google's 16-character App Password display format (`abcd efgh ijkl mnop`).
  public static func normalizeAppPassword(_ raw: String) -> String {
    String(
      raw.unicodeScalars.filter {
        !$0.properties.isWhitespace && $0.value != 0x200B && $0.value != 0xFEFF
      })
  }

  /// Quotes a string for RFC 3501 IMAP commands.
  public static func quoteIMAPString(_ value: String) -> String {
    let escaped =
      value
      .replacingOccurrences(of: "\\", with: "\\\\")
      .replacingOccurrences(of: "\"", with: "\\\"")
    return "\"\(escaped)\""
  }

  /// Parses `[APPENDUID <uidvalidity> <uid>]` from an IMAP `APPEND` OK response.
  public static func parseAppendUID(from responseText: String) -> String? {
    guard
      let regex = try? NSRegularExpression(
        pattern: #"\[APPENDUID\s+\d+\s+(\d+)\]"#,
        options: [.caseInsensitive]
      )
    else { return nil }
    let range = NSRange(responseText.startIndex..<responseText.endIndex, in: responseText)
    guard let match = regex.firstMatch(in: responseText, options: [], range: range),
      match.numberOfRanges >= 2,
      let uidRange = Range(match.range(at: 1), in: responseText)
    else { return nil }
    return String(responseText[uidRange])
  }

  /// Extracts the RFC-2822 `Date:` header from raw MIME and formats it as an IMAP `INTERNALDATE`
  /// (`"16-Dec-2026 11:30:00 -0800"`).
  public static func formatIMAPInternalDate(from rawMime: Data) -> String? {
    // Only inspect header bytes (up to first blank line or 8 KiB).
    let headerSlice = rawMime.prefix(8192)
    guard
      let text = String(data: headerSlice, encoding: .utf8)
        ?? String(data: headerSlice, encoding: .isoLatin1)
    else { return nil }

    let lines = text.components(separatedBy: "\n")
    var dateValue: String?
    for rawLine in lines {
      let line = rawLine.trimmingCharacters(in: .newlines)
      if line.isEmpty { break }
      if line.lowercased().hasPrefix("date:") {
        dateValue = String(line.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
        break
      }
    }
    guard let dateValue, !dateValue.isEmpty else { return nil }

    let parsedDate = parseRFC2822Date(dateValue)
    guard let parsedDate else { return nil }

    let out = DateFormatter()
    out.locale = Locale(identifier: "en_US_POSIX")
    out.timeZone = TimeZone(secondsFromGMT: 0)
    out.dateFormat = "dd-MMM-yyyy HH:mm:ss Z"
    return out.string(from: parsedDate)
  }

  private static func parseRFC2822Date(_ value: String) -> Date? {
    let formats = [
      "EEE, dd MMM yyyy HH:mm:ss Z",
      "EEE, d MMM yyyy HH:mm:ss Z",
      "dd MMM yyyy HH:mm:ss Z",
      "d MMM yyyy HH:mm:ss Z",
      "EEE, dd MMM yyyy HH:mm:ss zzz",
    ]
    let df = DateFormatter()
    df.locale = Locale(identifier: "en_US_POSIX")
    for fmt in formats {
      df.dateFormat = fmt
      if let d = df.date(from: value) {
        return d
      }
    }
    return nil
  }

  /// Normalizes bare `\n` line endings to `\r\n` as required by RFC 3501 IMAP literals.
  public static func ensureCRLF(_ data: Data) -> Data {
    var out = Data()
    out.reserveCapacity(data.count + 256)
    var prev: UInt8 = 0
    for byte in data {
      if byte == 0x0A && prev != 0x0D {
        out.append(0x0D)
      }
      out.append(byte)
      prev = byte
    }
    return out
  }

  // MARK: - TLS IMAP Session

  private func withAuthenticatedSession<T: Sendable>(
    password: String,
    _ body: (IMAPTLSSession) async throws -> T
  ) async throws -> T {
    guard !email.isEmpty, email.rangeOfCharacter(from: .controlCharacters) == nil,
      password.rangeOfCharacter(from: .controlCharacters) == nil
    else {
      throw IMAPRelayError.invalidConfiguration(
        "Check the address and app password for invalid characters.")
    }
    #if canImport(Network)
      let session = try await IMAPTLSSession.connect(host: host, port: port)
      defer { Task { await session.close() } }
      let loginCmd =
        "LOGIN \(Self.quoteIMAPString(email)) \(Self.quoteIMAPString(password))"
      let loginResp = try await session.sendCommand(loginCmd)
      guard loginResp.ok else {
        throw IMAPRelayError.authenticationFailed(loginResp.statusLine)
      }
      let result = try await body(session)
      _ = try? await session.sendCommand("LOGOUT")
      return result
    #else
      throw IMAPRelayError.unsupportedPlatform
    #endif
  }
}

#if canImport(Network)
  private struct IMAPResponse: Sendable {
    let ok: Bool
    let statusLine: String
    let fullText: String
  }

  private actor IMAPTLSSession {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "com.mac-relay.imap-tls")
    private var buffer = Data()
    private var tagCounter = 0

    private init(connection: NWConnection) {
      self.connection = connection
    }

    static func connect(host: String, port: Int) async throws -> IMAPTLSSession {
      guard let raw = UInt16(exactly: port), raw > 0, let nwPort = NWEndpoint.Port(rawValue: raw)
      else {
        throw IMAPRelayError.invalidConfiguration("Invalid port \(port).")
      }
      let params = NWParameters.tls
      let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
      let session = IMAPTLSSession(connection: conn)
      try await session.waitUntilReady()
      let greeting = try await session.readLine()
      guard greeting.uppercased().hasPrefix("* OK") else {
        await session.close()
        throw IMAPRelayError.connectionFailed("Unexpected server greeting: \(greeting)")
      }
      return session
    }

    func close() {
      connection.cancel()
    }

    func sendCommand(_ command: String, allowFailureTokens: [String] = []) async throws
      -> IMAPResponse
    {
      tagCounter += 1
      let tag = String(format: "A%04d", tagCounter)
      try await sendRaw(Data("\(tag) \(command)\r\n".utf8))
      return try await readTaggedResponse(tag: tag)
    }

    func sendAppendCommand(
      _ command: String, literal: Data, beforeInsert: (@Sendable () async throws -> Void)?
    ) async throws -> IMAPResponse {
      tagCounter += 1
      let tag = String(format: "A%04d", tagCounter)
      try await sendRaw(Data("\(tag) \(command)\r\n".utf8))
      // Expect server continuation `+ ...` before sending literal bytes.
      let cont = try await readLine()
      guard cont.hasPrefix("+") else {
        if cont.hasPrefix("\(tag) ") {
          return parseTaggedLine(cont, tag: tag, allLines: [cont])
        }
        throw IMAPRelayError.commandFailed(command: "APPEND", response: cont)
      }
      var payload = literal
      payload.append(contentsOf: [0x0D, 0x0A])
      try await beforeInsert?()
      try await sendRaw(payload)
      return try await readTaggedResponse(tag: tag)
    }

    private final class OnceResume<Value: Sendable>: @unchecked Sendable {
      private let lock = NSLock()
      private var continuation: CheckedContinuation<Value, Error>?

      init(_ continuation: CheckedContinuation<Value, Error>) {
        self.continuation = continuation
      }

      func resume(with result: Result<Value, Error>) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(with: result)
      }
    }

    private func waitUntilReady() async throws {
      try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
        let once = OnceResume(cont)
        connection.stateUpdateHandler = { state in
          switch state {
          case .ready:
            once.resume(with: .success(()))
          case .failed(let err):
            once.resume(with: .failure(IMAPRelayError.connectionFailed(err.localizedDescription)))
          case .cancelled:
            once.resume(with: .failure(IMAPRelayError.connectionFailed("Connection cancelled.")))
          default:
            break
          }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 15) {
          once.resume(with: .failure(IMAPRelayError.timeout))
        }
      }
    }

    private func sendRaw(_ data: Data) async throws {
      try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
        connection.send(
          content: data,
          completion: .contentProcessed { error in
            if let error {
              cont.resume(throwing: IMAPRelayError.connectionFailed(error.localizedDescription))
            } else {
              cont.resume()
            }
          }
        )
      }
    }

    private func readTaggedResponse(tag: String) async throws -> IMAPResponse {
      var lines: [String] = []
      while true {
        let line = try await readLine()
        lines.append(line)
        if line.hasPrefix("\(tag) ") {
          return parseTaggedLine(line, tag: tag, allLines: lines)
        }
      }
    }

    private func parseTaggedLine(_ line: String, tag: String, allLines: [String]) -> IMAPResponse {
      let rest = String(line.dropFirst(tag.count + 1))
      let ok = rest.uppercased().hasPrefix("OK")
      return IMAPResponse(ok: ok, statusLine: rest, fullText: allLines.joined(separator: "\n"))
    }

    private func readLine() async throws -> String {
      while true {
        if let nlIndex = buffer.firstIndex(of: 0x0A) {
          var lineData = buffer.subdata(in: buffer.startIndex..<nlIndex)
          buffer.removeSubrange(buffer.startIndex...nlIndex)
          if lineData.last == 0x0D {
            lineData.removeLast()
          }
          return String(data: lineData, encoding: .utf8)
            ?? String(data: lineData, encoding: .isoLatin1) ?? ""
        }
        let chunk = try await receiveChunk()
        buffer.append(chunk)
      }
    }

    private func receiveChunk() async throws -> Data {
      try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
        let once = OnceResume(cont)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) {
          data, _, isComplete, error in
          if let error {
            once.resume(with: .failure(IMAPRelayError.connectionFailed(error.localizedDescription)))
          } else if let data, !data.isEmpty {
            once.resume(with: .success(data))
          } else if isComplete {
            once.resume(
              with: .failure(IMAPRelayError.connectionFailed("Server closed connection.")))
          } else {
            once.resume(
              with: .failure(IMAPRelayError.connectionFailed("Empty read from IMAP server.")))
          }
        }
        queue.asyncAfter(deadline: .now() + 20) {
          once.resume(with: .failure(IMAPRelayError.timeout))
        }
      }
    }
  }
#endif
