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
  private let beforeMetadata: (@Sendable () async throws -> Void)?
  private let beforeInsert: (@Sendable () async throws -> Void)?
  private var createdLabels: Set<String> = []

  public init(
    host: String = IMAPGmailClient.defaultGmailHost,
    port: Int = IMAPGmailClient.defaultIMAPPort,
    email: String,
    credentialStore: IMAPCredentialStore,
    markAsRead: Bool = true,
    beforeMetadata: (@Sendable () async throws -> Void)? = nil,
    beforeInsert: (@Sendable () async throws -> Void)? = nil
  ) {
    self.beforeMetadata = beforeMetadata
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
          let resp = try await session.sendCommand(cmd)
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
          "CREATE \(Self.quotedMailbox(primaryMailbox))"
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
        // APPEND already succeeded. A cancellation or failure while adding secondary
        // labels must not discard its receipt and cause a duplicate on resume.
        let selResp = try? await session.sendCommand(
          "SELECT \(Self.quotedMailbox(primaryMailbox))")
        if selResp?.ok == true {
          for sublabel in extraLabels {
            if !createdLabels.contains(sublabel) {
              guard
                let result = try? await session.sendCommand(
                  "CREATE \(Self.quotedMailbox(sublabel))"
                ), result.ok || result.fullText.uppercased().contains("ALREADYEXISTS")
              else { continue }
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
      let session = try await IMAPTLSSession.connect(
        host: host, port: port, beforeMetadata: beforeMetadata)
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
  struct IMAPResponse: Sendable {
    let ok: Bool
    let statusLine: String
    let fullText: String
  }

  protocol IMAPCommandChannel: Actor {
    var beforeMetadata: (@Sendable () async throws -> Void)? { get }
    var tagCounter: Int { get set }
    func sendRaw(_ data: Data) async throws
    func readLine() async throws -> String
  }

  private actor IMAPTLSSession: IMAPCommandChannel {
    let beforeMetadata: (@Sendable () async throws -> Void)?
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "com.mac-relay.imap-tls")
    private var buffer = Data()
    var tagCounter = 0

    private init(connection: NWConnection, beforeMetadata: (@Sendable () async throws -> Void)?) {
      self.beforeMetadata = beforeMetadata
      self.connection = connection
    }

    static func connect(
      host: String, port: Int, beforeMetadata: (@Sendable () async throws -> Void)?
    ) async throws -> IMAPTLSSession {
      guard let raw = UInt16(exactly: port), raw > 0, let nwPort = NWEndpoint.Port(rawValue: raw)
      else {
        throw IMAPRelayError.invalidConfiguration("Invalid port \(port).")
      }
      let params = NWParameters.tls
      let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
      let session = IMAPTLSSession(connection: conn, beforeMetadata: beforeMetadata)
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

    func sendRaw(_ data: Data) async throws {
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

    func readLine() async throws -> String {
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

  extension IMAPCommandChannel {
    func sendCommand(_ command: String) async throws
      -> IMAPResponse
    {
      tagCounter += 1
      let tag = String(format: "A%04d", tagCounter)
      try Task.checkCancellation()
      if command != "LOGOUT" && command != "NOOP" && !command.hasPrefix("LOGIN ") {
        try await beforeMetadata?()
      }
      try await sendRaw(Data("\(tag) \(command)\r\n".utf8))
      return try await readTaggedResponse(tag: tag)
    }

    func sendAppendCommand(
      _ command: String, literal: Data, beforeInsert: (@Sendable () async throws -> Void)?
    ) async throws -> IMAPResponse {
      tagCounter += 1
      let tag = String(format: "A%04d", tagCounter)
      try Task.checkCancellation()
      try await beforeMetadata?()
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
      try Task.checkCancellation()
      try await beforeInsert?()
      try await sendRaw(payload)
      return try await readTaggedResponse(tag: tag)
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

  }
#endif
